// The socket's audit token identifies the connecting process even if its PID is reused.
#include <Security/Security.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <bsm/audit.h>
#include <string.h>

static int trusted(SecCodeRef guest, const unsigned char *pin) {
    CFDictionaryRef info = NULL;
    if (SecCodeCheckValidity(guest, kSecCSDefaultFlags, NULL) != errSecSuccess ||
        SecCodeCopySigningInformation(guest, kSecCSSigningInformation, &info) != errSecSuccess)
        return 0;
    CFStringRef identifier = CFDictionaryGetValue(info, kSecCodeInfoIdentifier);
    int ok = 0;
    if (!identifier || !CFEqual(identifier, CFSTR("net.tunscale.app"))) goto done;
    if (pin) {
        // Local ad-hoc builds have no Team ID. Pin the exact approved app build.
        CFDataRef hash = CFDictionaryGetValue(info, kSecCodeInfoUnique);
        ok = hash && CFDataGetLength(hash) == 20 && !memcmp(CFDataGetBytePtr(hash), pin, 20);
    } else {
        SecCodeRef self = NULL;
        CFDictionaryRef own = NULL;
        SecRequirementRef req = NULL;
        if (SecCodeCopySelf(kSecCSDefaultFlags, &self) == errSecSuccess &&
            SecCodeCopySigningInformation(self, kSecCSSigningInformation, &own) == errSecSuccess &&
            SecRequirementCreateWithString(CFSTR("anchor apple generic"), kSecCSDefaultFlags, &req) == errSecSuccess) {
            CFStringRef team = CFDictionaryGetValue(own, kSecCodeInfoTeamIdentifier);
            CFStringRef client = CFDictionaryGetValue(info, kSecCodeInfoTeamIdentifier);
            ok = team && client && CFEqual(team, client) &&
                SecCodeCheckValidity(guest, kSecCSDefaultFlags, req) == errSecSuccess;
        }
        if (req) CFRelease(req);
        if (own) CFRelease(own);
        if (self) CFRelease(self);
    }
done:
    CFRelease(info);
    return ok;
}

int tunscale_check_client(int fd, const unsigned char *pin) {
    audit_token_t token;
    socklen_t len = sizeof(token);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &len) || len != sizeof(token)) return 0;
    CFDataRef bytes = CFDataCreate(NULL, (const UInt8 *)&token, len);
    if (!bytes) return 0;
    const void *keys[] = { kSecGuestAttributeAudit }, *values[] = { bytes };
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, keys, values, 1, NULL, NULL);
    SecCodeRef guest = NULL;
    int ok = attrs && SecCodeCopyGuestWithAttributes(NULL, attrs, kSecCSDefaultFlags, &guest) == errSecSuccess &&
        trusted(guest, pin);
    if (guest) CFRelease(guest);
    if (attrs) CFRelease(attrs);
    CFRelease(bytes);
    return ok;
}
