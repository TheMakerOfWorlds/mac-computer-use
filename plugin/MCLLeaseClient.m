#import <Foundation/Foundation.h>
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>

#include "MCLLeaseClient.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#if defined(MCL_PLUGIN_TESTING) && MCL_PLUGIN_TESTING
#define MCL_TESTING_BUILD 1
#else
#define MCL_TESTING_BUILD 0
#include <SystemConfiguration/SystemConfiguration.h>
#endif

#if defined(MCL_ALLOW_ADHOC_PEER) && MCL_ALLOW_ADHOC_PEER
#define MCL_ADHOC_PEER 1
#else
#define MCL_ADHOC_PEER 0
#endif

#if !MCL_TESTING_BUILD && !MCL_ADHOC_PEER
#ifndef MCL_EXPECTED_TEAM_ID
#error "MCL_EXPECTED_TEAM_ID must be defined for non-ad-hoc builds"
#endif
#endif
#ifndef MCL_EXPECTED_BROKER_ID
#define MCL_EXPECTED_BROKER_ID "com.mac-control-lanes.app"
#endif

#define MCL_NONCE_BYTES 16
#define MCL_NONCE_HEX (MCL_NONCE_BYTES * 2)

_Static_assert(sizeof(audit_token_t) == 8 * sizeof(unsigned int), "unexpected audit_token_t layout");

static const char *brokerSocketPath(void) {
#if MCL_TESTING_BUILD
    const char *override = getenv("MCL_LOCKED_USE_TEST_SOCKET");
    if (override && override[0] == '/') return override;
#endif
    return MCL_LEASE_SOCKET_PATH;
}

static uint64_t monotonicNow(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static int remainingMilliseconds(uint64_t deadline) {
    uint64_t now = monotonicNow();
    if (now >= deadline) return 0;
    return (int)((deadline - now + UINT64_C(999999)) / UINT64_C(1000000));
}

static BOOL waitFor(int fd, short events, uint64_t deadline) {
    for (;;) {
        int milliseconds = remainingMilliseconds(deadline);
        if (milliseconds <= 0) return NO;
        struct pollfd descriptor = { .fd = fd, .events = events, .revents = 0 };
        int ready = poll(&descriptor, 1, milliseconds);
        if (ready < 0 && errno == EINTR) continue;
        if (ready != 1 || (descriptor.revents & POLLNVAL)) return NO;
        return YES;  // readiness, HUP or ERR: the following send/recv reports which.
    }
}

static int connectBroker(const char *path, uint64_t deadline) {
    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    size_t length = strlen(path);
    if (length == 0 || length >= sizeof(address.sun_path)) return -1;
    address.sun_len = (unsigned char)sizeof(address);
    address.sun_family = AF_UNIX;
    memcpy(address.sun_path, path, length + 1);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) != 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0 ||
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) != 0) {
        close(fd);
        return -1;
    }
    if (connect(fd, (const struct sockaddr *)&address, sizeof(address)) != 0) {
        if (errno != EINPROGRESS && errno != EINTR) { close(fd); return -1; }
        int error = 0;
        socklen_t errorLength = sizeof(error);
        if (!waitFor(fd, POLLOUT, deadline) ||
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &errorLength) != 0 || error != 0) {
            close(fd);
            return -1;
        }
    }
    return fd;
}

#if !MCL_TESTING_BUILD
static BOOL isSafeLiteral(const char *value, const char *allowed, size_t minimum, size_t maximum) {
    size_t length = strlen(value);
    if (length < minimum || length > maximum) return NO;
    for (size_t index = 0; index < length; index++) {
        if (!strchr(allowed, value[index])) return NO;
    }
    return YES;
}

static SecRequirementRef createBrokerRequirement(void) {
    const char *identifier = MCL_EXPECTED_BROKER_ID;
    if (!isSafeLiteral(identifier, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-", 1, 255))
        return NULL;
    char text[512];
#if MCL_ADHOC_PEER
    // Development-only staging: signing identifier match without an Apple anchor.
    int written = snprintf(text, sizeof(text), "identifier \"%s\"", identifier);
#else
    const char *team = MCL_EXPECTED_TEAM_ID;
    if (!isSafeLiteral(team, "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", 10, 10))
        return NULL;
    int written = snprintf(text, sizeof(text),
                           "anchor apple generic and identifier \"%s\" and "
                           "certificate 1[field.1.2.840.113635.100.6.2.6] exists and "
                           "certificate leaf[field.1.2.840.113635.100.6.1.13] exists and "
                           "certificate leaf[subject.OU] = \"%s\"",
                           identifier, team);
#endif
    if (written <= 0 || (size_t)written >= sizeof(text)) return NULL;
    NSString *expression = [NSString stringWithUTF8String:text];
    SecRequirementRef requirement = NULL;
    if (!expression ||
        SecRequirementCreateWithString((__bridge CFStringRef)expression, kSecCSDefaultFlags, &requirement) != errSecSuccess)
        return NULL;
    return requirement;
}

static BOOL consoleOwnerMatches(uid_t effective, uid_t real) {
    uid_t consoleUID = 0;
    gid_t consoleGID = 0;
    CFStringRef console = SCDynamicStoreCopyConsoleUser(NULL, &consoleUID, &consoleGID);
    if (!console) return NO;
    BOOL atLoginWindow = CFStringCompare(console, CFSTR("loginwindow"), 0) == kCFCompareEqualTo;
    CFRelease(console);
    return !atLoginWindow && consoleUID != 0 && effective == consoleUID && real == consoleUID;
}
#endif

/// Verifies the broker on the other end of `fd` before anything is sent to or trusted from it.
static BOOL verifyBrokerPeer(int fd) {
    audit_token_t token;
    socklen_t length = sizeof(token);
    memset(&token, 0, sizeof(token));
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) != 0 || length != sizeof(token)) return NO;
    uid_t effective = 0;
    gid_t group = 0;
    if (getpeereid(fd, &effective, &group) != 0) return NO;
    // BSM audit token layout (see libbsm audit_token_to_au32): val[1] = euid, val[3] = ruid.
    uid_t tokenEffective = (uid_t)token.val[1];
    uid_t tokenReal = (uid_t)token.val[3];
    if (tokenEffective != effective || tokenReal != effective) return NO;
#if MCL_TESTING_BUILD
    // Mock broker runs in the test process: same user, no code identity to pin.
    return effective == geteuid() ? YES : NO;
#else
    if (!consoleOwnerMatches(effective, tokenReal)) return NO;
    NSData *tokenData = [NSData dataWithBytes:&token length:sizeof(token)];
    NSDictionary *attributes = @{(__bridge NSString *)kSecGuestAttributeAudit: tokenData};
    SecCodeRef guest = NULL;
    if (SecCodeCopyGuestWithAttributes(NULL, (__bridge CFDictionaryRef)attributes, kSecCSDefaultFlags, &guest) != errSecSuccess ||
        !guest)
        return NO;
    SecRequirementRef requirement = createBrokerRequirement();
    BOOL valid = requirement && SecCodeCheckValidity(guest, kSecCSDefaultFlags, requirement) == errSecSuccess;
    if (requirement) CFRelease(requirement);
    CFRelease(guest);
    return valid;
#endif
}

static BOOL sendAll(int fd, const uint8_t *bytes, size_t length, uint64_t deadline) {
    size_t offset = 0;
    while (offset < length) {
        ssize_t count = send(fd, bytes + offset, length - offset, MSG_NOSIGNAL);
        if (count > 0) { offset += (size_t)count; continue; }
        if (count < 0 && errno == EINTR) continue;
        if (count < 0 && errno == EAGAIN && waitFor(fd, POLLOUT, deadline)) continue;
        return NO;
    }
    return YES;
}

static BOOL receiveAll(int fd, uint8_t *bytes, size_t length, uint64_t deadline) {
    size_t offset = 0;
    while (offset < length) {
        ssize_t count = recv(fd, bytes + offset, length - offset, 0);
        if (count > 0) { offset += (size_t)count; continue; }
        if (count < 0 && errno == EINTR) continue;
        if (count < 0 && errno == EAGAIN && waitFor(fd, POLLIN, deadline)) continue;
        return NO;  // EOF, reset or deadline
    }
    return YES;
}

static BOOL constantTimeEqual(const char *left, const char *right, size_t length) {
    unsigned char difference = 0;
    for (size_t index = 0; index < length; index++) difference |= (unsigned char)(left[index] ^ right[index]);
    return difference == 0;
}

static BOOL isStrictInteger(id value, long long expected) {
    if (![value isKindOfClass:[NSNumber class]]) return NO;
    CFTypeRef reference = (__bridge CFTypeRef)value;
    return CFGetTypeID(reference) == CFNumberGetTypeID() && !CFNumberIsFloatType((CFNumberRef)reference) &&
           [(NSNumber *)value longLongValue] == expected;
}

static BOOL decisionAllows(const uint8_t *payload, size_t length, const char *nonce) {
    @autoreleasepool {
        NSData *data = [NSData dataWithBytesNoCopy:(void *)payload length:length freeWhenDone:NO];
        id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (![object isKindOfClass:[NSDictionary class]]) return NO;
        NSDictionary *decision = object;
        id kind = decision[@"kind"], allow = decision[@"allow"], echoed = decision[@"nonce"];
        if (!isStrictInteger(decision[@"version"], 1)) return NO;
        if (![kind isKindOfClass:[NSString class]] || ![kind isEqualToString:@"unlock_decision"]) return NO;
        if (!allow || CFGetTypeID((__bridge CFTypeRef)allow) != CFBooleanGetTypeID() ||
            !CFBooleanGetValue((__bridge CFBooleanRef)allow))
            return NO;
        if (![echoed isKindOfClass:[NSString class]]) return NO;
        const char *echoedBytes = [(NSString *)echoed UTF8String];
        if (!echoedBytes || strlen(echoedBytes) != MCL_NONCE_HEX) return NO;
        return constantTimeEqual(echoedBytes, nonce, MCL_NONCE_HEX);
    }
}

static BOOL exchange(int fd, uint64_t deadline) {
    if (!verifyBrokerPeer(fd) || remainingMilliseconds(deadline) <= 0) return NO;

    uint8_t random[MCL_NONCE_BYTES];
    arc4random_buf(random, sizeof(random));
    char nonce[MCL_NONCE_HEX + 1];
    static const char hex[] = "0123456789abcdef";
    for (size_t index = 0; index < sizeof(random); index++) {
        nonce[index * 2] = hex[random[index] >> 4];
        nonce[index * 2 + 1] = hex[random[index] & 0x0f];
    }
    nonce[MCL_NONCE_HEX] = '\0';

    uint8_t request[4 + 128];
    int body = snprintf((char *)request + 4, sizeof(request) - 4,
                        "{\"version\":1,\"kind\":\"unlock_check\",\"nonce\":\"%s\"}", nonce);
    if (body <= 0 || (size_t)body >= sizeof(request) - 4) return NO;
    request[0] = (uint8_t)((uint32_t)body >> 24);
    request[1] = (uint8_t)((uint32_t)body >> 16);
    request[2] = (uint8_t)((uint32_t)body >> 8);
    request[3] = (uint8_t)body;
    if (!sendAll(fd, request, 4 + (size_t)body, deadline)) return NO;

    uint8_t header[4];
    if (!receiveAll(fd, header, sizeof(header), deadline)) return NO;
    uint32_t length = ((uint32_t)header[0] << 24) | ((uint32_t)header[1] << 16) | ((uint32_t)header[2] << 8) | header[3];
    if (length == 0 || length > MCL_LEASE_MAX_FRAME) return NO;
    uint8_t payload[MCL_LEASE_MAX_FRAME];
    if (!receiveAll(fd, payload, length, deadline)) return NO;
    BOOL allowed = decisionAllows(payload, length, nonce);
    memset(nonce, 0, sizeof(nonce));
    return allowed;
}

BOOL mclQueryBrokerUnlockLease(void) {
    uint64_t deadline = monotonicNow() + MCL_LEASE_DEADLINE_NS;
    int fd = connectBroker(brokerSocketPath(), deadline);
    if (fd < 0) return NO;
    BOOL allowed = exchange(fd, deadline);
    close(fd);
    return allowed && remainingMilliseconds(deadline) > 0 ? YES : NO;
}
