/* munch: from buhuo666/xiaomi-pad5-nabu-ipad-os userland/common-mainline/nabu_store16.m (MIT, (c) 2026 buhuo666 and project contributors; see src/appleid/LICENSE.nabu). */
/* iPadOS 16.5 (20F66) App Store AMSAnisette V1+V1.5 & ProvisionTask loopback relay.
 * Strictly for Store account authentication (auth.itunes.apple.com) via 127.0.0.1:6969.
 * Uses raw loopback POSIX TCP sockets to avoid NSURLSession/CFNetwork re-entrancy.
 * No credentials, tokens, MID/OTP values, or account identifiers are logged.
 */
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <mach-o/dyld.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <stdarg.h>
#include <sys/stat.h>
#include <unistd.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <os/log.h>

/* Privacy-safe console line helper (never prints emails, DSIDs, passwords, or tokens). */
static void store_console_log(const char *fmt, ...) {
    char body[384];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(body, sizeof(body), fmt, ap);
    va_end(ap);
    if (n <= 0) return;
    char line[448];
    int m = snprintf(line, sizeof(line), "store16[%s]: %s\n", getprogname() ?: "?", body);
    if (m <= 0) return;
    if (m >= (int)sizeof(line)) m = (int)sizeof(line) - 1;
    int fd = open("/dev/console", O_WRONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd >= 0) {
        (void)write(fd, line, (size_t)m);
        close(fd);
    }
}

static NSData *loopback_http_port_to(uint16_t port, const char *method, const char *path, const char *content_type, NSData *body, long *status_out, int timeout_sec) {
    if (status_out) *status_out = 0;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes);
    struct timeval tv = {timeout_sec > 0 ? timeout_sec : 15, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    struct sockaddr_in addr = {
        .sin_len = sizeof addr,
        .sin_family = AF_INET,
        .sin_port = htons(port),
        .sin_addr = {.s_addr = htonl(INADDR_LOOPBACK)}
    };
    if (connect(fd, (struct sockaddr *)&addr, sizeof addr) != 0) {
        close(fd);
        return nil;
    }
    NSMutableData *req = [NSMutableData data];
    NSString *hdr = [NSString stringWithFormat:
        @"%s %s HTTP/1.1\r\nHost: 127.0.0.1:%u\r\nConnection: close\r\nContent-Length: %lu\r\n%s%s%s\r\n",
        method, path, (unsigned)port, (unsigned long)body.length,
        content_type ? "Content-Type: " : "",
        content_type ? content_type : "",
        content_type ? "\r\n" : ""];
    [req appendData:[hdr dataUsingEncoding:NSUTF8StringEncoding]];
    if (body.length > 0) [req appendData:body];
    const uint8_t *p = req.bytes;
    size_t rem = req.length;
    while (rem > 0) {
        ssize_t n = send(fd, p, rem, 0);
        if (n <= 0) { close(fd); return nil; }
        p += n;
        rem -= (size_t)n;
    }
    NSMutableData *resp = [NSMutableData data];
    uint8_t buf[8192];
    ssize_t n;
    while (resp.length < 131072 && (n = recv(fd, buf, sizeof buf, 0)) > 0) {
        [resp appendBytes:buf length:(size_t)n];
    }
    close(fd);
    if (resp.length < 12) return nil;
    const char *rb = (const char *)resp.bytes;
    const char *end = memmem(rb, resp.length, "\r\n\r\n", 4);
    if (!end) return nil;
    int status = 0;
    sscanf(rb, "HTTP/%*s %d", &status);
    if (status_out) *status_out = status;
    size_t body_off = (size_t)((end + 4) - rb);
    if (body_off >= resp.length) return [NSData data];
    return [NSData dataWithBytes:rb + body_off length:resp.length - body_off];
}

static NSData *loopback_http_port(uint16_t port, const char *method, const char *path, const char *content_type, NSData *body, long *status_out) {
    return loopback_http_port_to(port, method, path, content_type, body, status_out, 15);
}

static int64_t store_monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000LL);
}

static BOOL store_prefer_sapd(void) {
    FILE *f = fopen("/private/var/nabu_auth/mescal_prefer_sapd", "r");
    if (!f) return NO;
    int ch = fgetc(f);
    fclose(f);
    return ch == '1';
}

static NSData *loopback_http(const char *method, const char *path, const char *content_type, NSData *body, long *status_out) {
    return loopback_http_port(6969, method, path, content_type, body, status_out);
}

static uint64_t extract_dsid(id account) {
    if (!account) return 0;
    for (NSString *selName in @[@"ams_DSID", @"aa_personID", @"dsid"]) {
        SEL s = sel_registerName(selName.UTF8String);
        if ([account respondsToSelector:s]) {
            id v = ((id(*)(id, SEL))objc_msgSend)(account, s);
            if ([v isKindOfClass:NSNumber.class]) {
                uint64_t d = [(NSNumber *)v unsignedLongLongValue];
                if (d > 0) return d;
            } else if ([v isKindOfClass:NSString.class]) {
                uint64_t d = strtoull([(NSString *)v UTF8String], NULL, 10);
                if (d > 0) return d;
            }
        }
    }
    if ([account respondsToSelector:sel_registerName("accountPropertyForKey:")]) {
        for (NSString *k in @[@"dsid", @"personID"]) {
            id v = ((id(*)(id, SEL, id))objc_msgSend)(account, sel_registerName("accountPropertyForKey:"), k);
            if ([v isKindOfClass:NSNumber.class]) {
                uint64_t d = [(NSNumber *)v unsignedLongLongValue];
                if (d > 0) return d;
            } else if ([v isKindOfClass:NSString.class]) {
                uint64_t d = strtoull([(NSString *)v UTF8String], NULL, 10);
                if (d > 0) return d;
            }
        }
    }
    return 0;
}

static NSDictionary *fetch_json_dict(const char *method, const char *path, const char *ctype, NSData *body, long *st_out) {
    long st = 0;
    NSData *d = loopback_http(method, path, ctype, body, &st);
    if (st_out) *st_out = st;
    if (st != 200 || d.length == 0) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? (NSDictionary *)obj : nil;
}

static id (*orig_ams_ihdrs)(id, SEL, id, id, long);
static id hook_ams_ihdrs(id self, SEL cmd, id req, id account, long type) {
    if (type == 2L) {
        long st = 0;
        NSDictionary *h = fetch_json_dict("GET", "/store", NULL, nil, &st);
        if (h && [h[@"X-Apple-AMD"] isKindOfClass:NSString.class] && [h[@"X-Apple-AMD-M"] isKindOfClass:NSString.class]) {
            NSMutableDictionary *out = [NSMutableDictionary dictionary];
            for (NSString *k in @[@"X-Apple-AMD", @"X-Apple-AMD-M", @"X-Apple-AMD-RINFO", @"X-Apple-AMD-LU"]) {
                if ([h[k] isKindOfClass:NSString.class] && [h[k] length] > 0) out[k] = h[k];
            }
            os_log(OS_LOG_DEFAULT, "NABU STORE16 ams-headers type=2 ok=1 status=%{public}ld count=%{public}lu", st, (unsigned long)out.count);
            return out;
        }
        os_log(OS_LOG_DEFAULT, "NABU STORE16 ams-headers type=2 ok=0 status=%{public}ld", st);
    } else if (type == 1L) {
        uint64_t dsid = extract_dsid(account);
        if (dsid == 0ULL || dsid == UINT64_MAX || dsid == (UINT64_MAX - 1ULL)) return @{};
        char path[96];
        snprintf(path, sizeof path, "/md?dsid=%llu", (unsigned long long)dsid);
        long st = 0;
        NSDictionary *h = fetch_json_dict("GET", path, NULL, nil, &st);
        if (st == 200 && h && [h[@"X-Apple-MD"] isKindOfClass:NSString.class] && [h[@"X-Apple-MD-M"] isKindOfClass:NSString.class]) {
            os_log(OS_LOG_DEFAULT, "NABU STORE16 ams-headers type=1 ok=1 status=200");
            return @{@"X-Apple-MD": h[@"X-Apple-MD"], @"X-Apple-MD-M": h[@"X-Apple-MD-M"]};
        }
        if (st == 404) {
            os_log(OS_LOG_DEFAULT, "NABU STORE16 ams-headers type=1 unprovisioned=1 status=404");
            return @{};
        }
        os_log(OS_LOG_DEFAULT, "NABU STORE16 ams-headers type=1 ok=0 status=%{public}ld", st);
    }
    return orig_ams_ihdrs ? orig_ams_ihdrs(self, cmd, req, account, type) : nil;
}

static id (*orig_ams_action)(id, SEL, id, id, id, long, id);
static id hook_ams_action(id self, SEL cmd, id actionName, id actionData, id account, long type, id bag) {
    const char *an = [actionName isKindOfClass:NSString.class] ? [(NSString *)actionName UTF8String] : "nil";
    unsigned long dlen = [actionData isKindOfClass:NSData.class] ? (unsigned long)[(NSData *)actionData length] : 0UL;
    os_log(OS_LOG_DEFAULT, "NABU STORE16 ams-action name=%{public}s type=%{public}ld bytes=%{public}lu", an ?: "nil", type, dlen);
    return orig_ams_action ? orig_ams_action(self, cmd, actionName, actionData, account, type, bag) : nil;
}

static pthread_mutex_t g_reprov_mu = PTHREAD_MUTEX_INITIALIZER;
static int64_t g_last_reprov[4] = {0, 0, 0, 0};

static BOOL trigger_erase(long type, id account, BOOL *limited_out) {
    if (limited_out) *limited_out = NO;
    if (type != 1L && type != 2L) return NO;
    uint64_t dsid = (type == 1L) ? extract_dsid(account) : 0ULL;
    if (type == 1L && (dsid == 0ULL || dsid == UINT64_MAX || dsid == (UINT64_MAX - 1ULL))) return NO;
    int64_t now = (int64_t)time(NULL);
    pthread_mutex_lock(&g_reprov_mu);
    if (g_last_reprov[type] != 0 && now >= g_last_reprov[type] && (now - g_last_reprov[type]) < 15LL) {
        pthread_mutex_unlock(&g_reprov_mu);
        if (limited_out) *limited_out = YES;
        return NO;
    }
    g_last_reprov[type] = now;
    pthread_mutex_unlock(&g_reprov_mu);
    char path[96];
    if (type == 2L) snprintf(path, sizeof path, "/store/erase");
    else snprintf(path, sizeof path, "/md/erase?dsid=%llu", (unsigned long long)dsid);
    long st = 0;
    (void)loopback_http("POST", path, NULL, nil, &st);
    os_log(OS_LOG_DEFAULT, "NABU STORE16 ams-erase type=%{public}ld status=%{public}ld", type, st);
    return st == 200;
}

static id (*orig_ams_erase)(id, SEL, long, id);
static id hook_ams_erase(id self, SEL cmd, long type, id account) {
    if (type == 1L || type == 2L) {
        BOOL limited = NO;
        if (trigger_erase(type, account, &limited)) {
            Class actCls = objc_getClass("AMSURLAction");
            if (actCls) {
                id retry = ((id(*)(id, SEL))objc_msgSend)((id)actCls, sel_registerName("retryAction"));
                if (retry) return retry;
            }
        }
        if (limited) return nil;
    }
    return orig_ams_erase ? orig_ams_erase(self, cmd, type, account) : nil;
}

static id (*orig_ams_sync)(id, SEL, id, long, id, id);
static id hook_ams_sync(id self, SEL cmd, id actionData, long type, id account, id bag) {
    if (type == 1L || type == 2L) {
        BOOL limited = NO;
        if (trigger_erase(type, account, &limited)) {
            Class actCls = objc_getClass("AMSURLAction");
            if (actCls) {
                id retry = ((id(*)(id, SEL))objc_msgSend)((id)actCls, sel_registerName("retryAction"));
                if (retry) return retry;
            }
        }
        if (limited) return nil;
    }
    return orig_ams_sync ? orig_ams_sync(self, cmd, actionData, type, account, bag) : nil;
}

static NSData *(*orig_prov_start)(id, SEL, uint32_t *, NSError *__autoreleasing *);
static NSData *hook_prov_start(id self, SEL cmd, uint32_t *outSessionID, NSError *__autoreleasing *error) {
    long type = [self respondsToSelector:sel_registerName("type")] ? ((long(*)(id, SEL))objc_msgSend)(self, sel_registerName("type")) : 0L;
    id account = [self respondsToSelector:sel_registerName("account")] ? ((id(*)(id, SEL))objc_msgSend)(self, sel_registerName("account")) : nil;
    id dataObj = [self respondsToSelector:sel_registerName("data")] ? ((id(*)(id, SEL))objc_msgSend)(self, sel_registerName("data")) : nil;
    NSData *spim = [dataObj isKindOfClass:NSData.class] ? (NSData *)dataObj : nil;
    uint64_t dsid = (type == 1L) ? extract_dsid(account) : 0ULL;
    BOOL relay = spim.length > 0 && (type == 2L || (type == 1L && dsid > 0ULL && dsid != UINT64_MAX && dsid != (UINT64_MAX - 1ULL)));
    if (!relay) return orig_prov_start ? orig_prov_start(self, cmd, outSessionID, error) : nil;
    char path[96];
    if (type == 2L) snprintf(path, sizeof path, "/store/start");
    else snprintf(path, sizeof path, "/md/start?dsid=%llu", (unsigned long long)dsid);
    long st = 0;
    NSDictionary *d = fetch_json_dict("POST", path, "application/octet-stream", spim, &st);
    uint32_t sid = [d[@"session_id"] isKindOfClass:NSNumber.class] ? [d[@"session_id"] unsignedIntValue] : 0u;
    NSData *cpim = [d[@"cpim"] isKindOfClass:NSString.class]
        ? [[NSData alloc] initWithBase64EncodedString:d[@"cpim"] options:NSDataBase64DecodingIgnoreUnknownCharacters] : nil;
    if (sid > 0u && cpim.length > 0) {
        if (outSessionID) *outSessionID = sid;
        if (error) *error = nil;
        os_log(OS_LOG_DEFAULT, "NABU STORE16 prov-start ok=1 type=%{public}ld cpim=%{public}lu", type, (unsigned long)cpim.length);
        return cpim;
    }
    os_log(OS_LOG_DEFAULT, "NABU STORE16 prov-start ok=0 type=%{public}ld status=%{public}ld", type, st);
    if (error) *error = [NSError errorWithDomain:@"AMSErrorDomain" code:307 userInfo:nil];
    return nil;
}

static BOOL (*orig_prov_finish)(id, SEL, id, uint32_t, NSError *__autoreleasing *);
static BOOL hook_prov_finish(id self, SEL cmd, id result, uint32_t sessionID, NSError *__autoreleasing *error) {
    long type = [self respondsToSelector:sel_registerName("type")] ? ((long(*)(id, SEL))objc_msgSend)(self, sel_registerName("type")) : 0L;
    id account = [self respondsToSelector:sel_registerName("account")] ? ((id(*)(id, SEL))objc_msgSend)(self, sel_registerName("account")) : nil;
    uint64_t dsid = (type == 1L) ? extract_dsid(account) : 0ULL;
    BOOL relay = sessionID > 0u && (type == 2L || (type == 1L && dsid > 0ULL && dsid != UINT64_MAX && dsid != (UINT64_MAX - 1ULL)));
    if (!relay) return orig_prov_finish ? orig_prov_finish(self, cmd, result, sessionID, error) : NO;
    id obj = (result && [result respondsToSelector:sel_registerName("object")])
        ? ((id(*)(id, SEL))objc_msgSend)(result, sel_registerName("object")) : nil;
    NSDictionary *dict = [obj isKindOfClass:NSDictionary.class] ? (NSDictionary *)obj : nil;
    id si = dict[@"settingInfo"];
    id tk = dict[@"transportKey"];
    NSString *siStr = [si isKindOfClass:NSString.class] ? si : ([si isKindOfClass:NSData.class] ? [(NSData *)si base64EncodedStringWithOptions:0] : nil);
    NSString *tkStr = [tk isKindOfClass:NSString.class] ? tk : ([tk isKindOfClass:NSData.class] ? [(NSData *)tk base64EncodedStringWithOptions:0] : nil);
    if (!siStr.length || !tkStr.length) {
        os_log(OS_LOG_DEFAULT, "NABU STORE16 prov-finish ok=0 type=%{public}ld missing=1", type);
        if (error) *error = [NSError errorWithDomain:@"AMSErrorDomain" code:307 userInfo:nil];
        return NO;
    }
    NSData *payload = [NSJSONSerialization dataWithJSONObject:@{@"settingInfo": siStr, @"transportKey": tkStr} options:0 error:nil];
    char path[128];
    if (type == 2L) snprintf(path, sizeof path, "/store/finish?session_id=%u", sessionID);
    else snprintf(path, sizeof path, "/md/finish?dsid=%llu&session_id=%u", (unsigned long long)dsid, sessionID);
    long st = 0;
    (void)loopback_http("POST", path, "application/json", payload, &st);
    os_log(OS_LOG_DEFAULT, "NABU STORE16 prov-finish ok=%{public}d type=%{public}ld status=%{public}ld", st == 200, type, st);
    if (st == 200) { if (error) *error = nil; return YES; }
    if (error) *error = [NSError errorWithDomain:@"AMSErrorDomain" code:307 userInfo:nil];
    return NO;
}

static pthread_mutex_t g_token_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_token_cv = PTHREAD_COND_INITIALIZER;
static char g_api_token[1536] = "";

/* Dynamic storefront state: falls back to US 143441-1,29 only until the user's real
 * storefront is observed from a signed-in ACAccount or X-Set-Apple-Store-Front. */
static NSString *const kFallbackStorefront = @"143441-1,29";
static pthread_mutex_t g_sf_mu = PTHREAD_MUTEX_INITIALIZER;
static NSString *g_storefront = nil;
static BOOL g_storefront_authoritative = NO;
static time_t g_sf_last_check = 0;
static time_t g_sf_mtime = 0;
static off_t g_sf_size = -1;

static BOOL store_valid_storefront(NSString *sf) {
    if (![sf isKindOfClass:NSString.class]) return NO;
    NSString *t = [sf stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (t.length < 6 || t.length > 32) return NO;
    for (NSUInteger i = 0; i < 6; i++) {
        unichar c = [t characterAtIndex:i];
        if (c < '0' || c > '9') return NO;
    }
    for (NSUInteger i = 6; i < t.length; i++) {
        unichar c = [t characterAtIndex:i];
        if (!((c >= '0' && c <= '9') || c == '-' || c == ',' || c == ' ')) return NO;
    }
    return YES;
}

static NSString *store_clean_storefront(NSString *sf) {
    if (![sf isKindOfClass:NSString.class]) return nil;
    NSString *t = [sf stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSRange semi = [t rangeOfString:@";"];
    if (semi.location != NSNotFound) t = [t substringToIndex:semi.location];
    t = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!store_valid_storefront(t)) return nil;
    /* /auth/v1/native/fast with MacAppStore (dt:1) returns Mac storefront suffix ",13".
     * Normalize ",13" -> ",29" (iOS) while preserving every country's region-language prefix. */
    if ([t hasSuffix:@",13"]) {
        t = [[t substringToIndex:t.length - 3] stringByAppendingString:@",29"];
    }
    return t;
}

static void store_load_storefront_locked(void) {
    time_t now = time(NULL);
    if (g_sf_last_check != 0 && now == g_sf_last_check) return;
    g_sf_last_check = now;
    static const char *const kPaths[2] = {
        "/private/var/tmp/nabu_storefront.txt",
        "/private/var/nabu_auth/storefront.txt",
    };
    for (int i = 0; i < 2; i++) {
        struct stat st;
        if (stat(kPaths[i], &st) != 0 || st.st_size <= 0 || st.st_size > 128) continue;
        if (g_storefront.length && st.st_mtime == g_sf_mtime && st.st_size == g_sf_size) return;
        NSString *p = [NSString stringWithUTF8String:kPaths[i]];
        NSString *raw = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
        NSString *clean = store_clean_storefront(raw);
        if (clean.length) {
            g_storefront = [clean copy];
            g_storefront_authoritative = YES;
            g_sf_mtime = st.st_mtime;
            g_sf_size = st.st_size;
            return;
        }
    }
}

static NSString *store_current_storefront(BOOL *auth_out) {
    pthread_mutex_lock(&g_sf_mu);
    store_load_storefront_locked();
    NSString *sf = g_storefront.length ? g_storefront : kFallbackStorefront;
    BOOL auth = g_storefront_authoritative && g_storefront.length > 0;
    pthread_mutex_unlock(&g_sf_mu);
    if (auth_out) *auth_out = auth;
    return sf;
}

static void store_record_storefront(NSString *raw, BOOL authoritative, const char *src) {
    NSString *clean = store_clean_storefront(raw);
    if (!clean.length) return;
    BOOL changed = NO;
    pthread_mutex_lock(&g_sf_mu);
    store_load_storefront_locked();
    if (!g_storefront.length ||
        (authoritative && (!g_storefront_authoritative || ![g_storefront isEqualToString:clean])) ||
        (!g_storefront_authoritative && ![g_storefront isEqualToString:clean])) {
        g_storefront = [clean copy];
        if (authoritative) g_storefront_authoritative = YES;
        changed = YES;
    }
    pthread_mutex_unlock(&g_sf_mu);
    if (changed) {
        NSData *d = [[clean stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
        if ([d writeToFile:@"/private/var/tmp/nabu_storefront.txt" atomically:YES]) {
            (void)chmod("/private/var/tmp/nabu_storefront.txt", 0666);
        }
        if (authoritative) {
            if ([d writeToFile:@"/private/var/nabu_auth/storefront.txt" atomically:YES]) {
                (void)chmod("/private/var/nabu_auth/storefront.txt", 0644);
            }
        }
        os_log(OS_LOG_DEFAULT, "NABU STORE16 storefront=%{public}s auth=%{public}d src=%{public}s proc=%{public}s",
               clean.UTF8String, authoritative ? 1 : 0, src ?: "?", getprogname());
        store_console_log("storefront=%s auth=%d src=%s", clean.UTF8String, authoritative ? 1 : 0, src ?: "?");
    }
}

static void capture_api_token(NSData *data) {
    if (![data isKindOfClass:NSData.class] || data.length < 40 || data.length > 65536) return;
    NSString *str = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    const char *body = str.UTF8String;
    if (!body) return;
    char best[1536] = "";
    size_t best_len = 0;
    for (const char *p = body; *p != '\0'; p++) {
        if (*p == '"') {
            const char *end = strchr(p + 1, '"');
            if (!end) break;
            size_t len = (size_t)(end - p - 1);
            if (len > best_len && len < sizeof(best)) {
                best_len = len;
                memcpy(best, p + 1, len);
                best[len] = '\0';
            }
            p = end;
        }
    }
    if (best_len > 40) {
        pthread_mutex_lock(&g_token_mu);
        BOOL changed = (strcmp(g_api_token, best) != 0);
        if (changed) {
            strlcpy(g_api_token, best, sizeof(g_api_token));
            pthread_cond_broadcast(&g_token_cv);
        }
        pthread_mutex_unlock(&g_token_mu);
        if (changed) {
            NSData *td = [NSData dataWithBytes:best length:best_len];
            [td writeToFile:@"/private/var/tmp/nabu_api_token.txt" atomically:YES];
            os_log(OS_LOG_DEFAULT, "NABU STORE16 api-token captured=1 bytes=%{public}zu", best_len);
        }
    }
}

static id make_media_token(void) {
    Class tokCls = objc_getClass("AMSMediaToken");
    if (!tokCls) return nil;
    char buf[1536] = "";
    pthread_mutex_lock(&g_token_mu);
    if (g_api_token[0] == '\0') {
        NSString *disk = [NSString stringWithContentsOfFile:@"/private/var/nabu_auth/api_token.txt" encoding:NSUTF8StringEncoding error:nil];
        if (disk.length <= 40) {
            disk = [NSString stringWithContentsOfFile:@"/private/var/tmp/nabu_api_token.txt" encoding:NSUTF8StringEncoding error:nil];
        }
        disk = [disk stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (disk.length > 40 && disk.length < sizeof(g_api_token)) {
            strlcpy(g_api_token, disk.UTF8String, sizeof(g_api_token));
        }
    }
    strlcpy(buf, g_api_token, sizeof(buf));
    pthread_mutex_unlock(&g_token_mu);
    if (buf[0] == '\0') return nil;
    NSString *tok = [NSString stringWithUTF8String:buf];
    NSDate *exp = [NSDate dateWithTimeIntervalSinceNow:86400.0];
    return ((id(*)(id, SEL, id, id, double, BOOL))objc_msgSend)(
        [tokCls alloc], sel_registerName("initWithString:expirationDate:lifetime:valid:"),
        tok, exp, 86400.0, YES);
}

static _Atomic int64_t s_primary_skip_until_ms = 0;

static NSData *sapd_sign(NSData *data) {
    if (![data isKindOfClass:NSData.class] || data.length == 0 || data.length > 65536) return nil;
    BOOL prefer_sapd = store_prefer_sapd();
    uint16_t p1 = prefer_sapd ? 8099 : 6969;
    const char *path1 = prefer_sapd ? "/sign" : "/v1/mescal-sign";
    int to1 = prefer_sapd ? 4 : 6;
    uint16_t p2 = prefer_sapd ? 6969 : 8099;
    const char *path2 = prefer_sapd ? "/v1/mescal-sign" : "/sign";
    int to2 = prefer_sapd ? 6 : 4;
    int64_t now = store_monotonic_ms();
    BOOL skip_primary = (now < atomic_load(&s_primary_skip_until_ms));
    long st = 0;
    NSData *sig = nil;
    if (!skip_primary) {
        sig = loopback_http_port_to(p1, "POST", path1, "application/octet-stream", data, &st, to1);
        if (st != 200 || sig.length == 0) {
            long st2 = 0;
            NSData *sig2 = loopback_http_port_to(p2, "POST", path2, "application/octet-stream", data, &st2, to2);
            if (st2 == 200 && sig2.length > 0) {
                atomic_store(&s_primary_skip_until_ms, now + 30000LL);
                sig = sig2;
                st = st2;
            }
        }
    } else {
        sig = loopback_http_port_to(p2, "POST", path2, "application/octet-stream", data, &st, to2);
        if (st != 200 || sig.length == 0) {
            long st1 = 0;
            NSData *sig1 = loopback_http_port_to(p1, "POST", path1, "application/octet-stream", data, &st1, to1);
            if (st1 == 200 && sig1.length > 0) {
                atomic_store(&s_primary_skip_until_ms, 0);
                sig = sig1;
                st = st1;
            }
        }
    }
    if (st != 200 || sig.length == 0) {
        os_log(OS_LOG_DEFAULT, "NABU STORE16 mescal-sign failed st=%{public}ld in=%{public}lu", st, (unsigned long)data.length);
        return nil;
    }
    static _Atomic uint32_t s_mescal_cnt = 0;
    uint32_t c = atomic_fetch_add(&s_mescal_cnt, 1u) + 1u;
    if (c <= 10u || (c % 50u) == 0u) {
        os_log(OS_LOG_DEFAULT, "NABU STORE16 mescal-sign ok=1 #%u bytes=%{public}lu", c, (unsigned long)sig.length);
    }
    return sig;
}

static NSData *(*orig_mescal_sess_sign)(id, SEL, id, id, NSError *__autoreleasing *);
static NSData *hook_mescal_sess_sign(id self, SEL cmd, id data, id bag, NSError *__autoreleasing *err) {
    NSData *sig = sapd_sign(data);
    if (sig.length > 0) { if (err) *err = nil; return sig; }
    return orig_mescal_sess_sign ? orig_mescal_sess_sign(self, cmd, data, bag, err) : nil;
}

/* 20F66 AMSMescal +signatureFromData:... verified at 0x18fcfe6bc to return raw NSData *. */
static NSData *(*orig_mescal_cls_sig)(id, SEL, id, NSInteger, id, NSError *__autoreleasing *);
static NSData *hook_mescal_cls_sig(id self, SEL cmd, id data, NSInteger type, id bag, NSError *__autoreleasing *err) {
    NSData *sig = sapd_sign(data);
    if (sig.length > 0) { if (err) *err = nil; return sig; }
    return orig_mescal_cls_sig ? orig_mescal_cls_sig(self, cmd, data, type, bag, err) : nil;
}

static NSData *(*orig_mescal_cls_sig_contract)(id, SEL, id, NSInteger, id, NSError *__autoreleasing *);
static NSData *hook_mescal_cls_sig_contract(id self, SEL cmd, id data, NSInteger type, id contract, NSError *__autoreleasing *err) {
    NSData *sig = sapd_sign(data);
    if (sig.length > 0) { if (err) *err = nil; return sig; }
    return orig_mescal_cls_sig_contract ? orig_mescal_cls_sig_contract(self, cmd, data, type, contract, err) : nil;
}

static NSData *(*orig_mescal_cls_sig_contract_lk)(id, SEL, id, NSInteger, id, id, NSError *__autoreleasing *);
static NSData *hook_mescal_cls_sig_contract_lk(id self, SEL cmd, id data, NSInteger type, id contract, id logKey, NSError *__autoreleasing *err) {
    NSData *sig = sapd_sign(data);
    if (sig.length > 0) { if (err) *err = nil; return sig; }
    return orig_mescal_cls_sig_contract_lk ? orig_mescal_cls_sig_contract_lk(self, cmd, data, type, contract, logKey, err) : nil;
}

static id (*orig_mescal_cls_sig_promise)(id, SEL, id, NSInteger, id);
static id hook_mescal_cls_sig_promise(id self, SEL cmd, id data, NSInteger type, id bag) {
    NSData *sig = [data isKindOfClass:NSData.class] ? sapd_sign(data) : nil;
    Class pCls = objc_getClass("AMSPromise");
    if (sig.length > 0 && pCls) {
        id prom = ((id(*)(id, SEL, id))objc_msgSend)((id)pCls, sel_registerName("promiseWithResult:"), sig);
        if (prom) return prom;
    }
    return orig_mescal_cls_sig_promise ? orig_mescal_cls_sig_promise(self, cmd, data, type, bag) : nil;
}

static id (*orig_mescal_sess_sign_promise)(id, SEL, id, id);
static id hook_mescal_sess_sign_promise(id self, SEL cmd, id data, id bag) {
    NSData *sig = [data isKindOfClass:NSData.class] ? sapd_sign(data) : nil;
    Class pCls = objc_getClass("AMSPromise");
    if (sig.length > 0 && pCls) {
        id prom = ((id(*)(id, SEL, id))objc_msgSend)((id)pCls, sel_registerName("promiseWithResult:"), sig);
        if (prom) return prom;
    }
    return orig_mescal_sess_sign_promise ? orig_mescal_sess_sign_promise(self, cmd, data, bag) : nil;
}

static NSData *(*orig_mescal_fp_sign)(id, SEL, id, NSError *__autoreleasing *);
static NSData *hook_mescal_fp_sign(id self, SEL cmd, id data, NSError *__autoreleasing *err) {
    NSData *sig = sapd_sign(data);
    if (sig.length > 0) { if (err) *err = nil; return sig; }
    return orig_mescal_fp_sign ? orig_mescal_fp_sign(self, cmd, data, err) : nil;
}

/* 20F66 AMSMescalFairPlay lifecycle fallback, SSVFairPlay SAP/Subscription guards,
 * AMSFairPlayContext/AMSKeybag guards, AMSKeybag kbsync, and purchase thinning strip. */
static const void *kFpStubKey = &kFpStubKey;
typedef id (*store_alloc_fn_t)(id, SEL) __attribute__((ns_returns_retained));
typedef id (*fp_init_fn_t)(__attribute__((ns_consumed)) id, SEL, NSInteger, NSError *__autoreleasing *) __attribute__((ns_returns_retained));
static fp_init_fn_t orig_fp_init_type;

__attribute__((ns_returns_retained))
static id hook_fp_init_type(__attribute__((ns_consumed)) id self, SEL cmd, NSInteger type, NSError *__autoreleasing *err) {
    NSError *e = nil;
    id res = orig_fp_init_type ? orig_fp_init_type(self, cmd, type, &e) : nil;
    if (res) {
        if (err) *err = e;
        return res;
    }
    if (err) *err = nil;
    Class cls = objc_getClass("AMSMescalFairPlay");
    if (!cls) return nil;
    id stub = ((store_alloc_fn_t)objc_msgSend)((id)cls, sel_registerName("alloc"));
    if (stub) objc_setAssociatedObject(stub, kFpStubKey, @YES, OBJC_ASSOCIATION_RETAIN);
    return stub;
}

static id (*orig_fp_exchange_data)(id, SEL, id, NSError *__autoreleasing *);
static id hook_fp_exchange_data(id self, SEL cmd, id data, NSError *__autoreleasing *err) {
    if (objc_getAssociatedObject(self, kFpStubKey)) {
        if (err) *err = nil;
        return [NSData data];
    }
    return orig_fp_exchange_data ? orig_fp_exchange_data(self, cmd, data, err) : nil;
}

static BOOL hook_fp_is_complete(id self, SEL cmd) { (void)self; (void)cmd; return YES; }

static BOOL (*orig_fp_verify_sig)(id, SEL, id, id, NSError *__autoreleasing *);
static BOOL hook_fp_verify_sig(id self, SEL cmd, id sig, id data, NSError *__autoreleasing *err) {
    if (objc_getAssociatedObject(self, kFpStubKey)) {
        if (err) *err = nil;
        return YES;
    }
    return orig_fp_verify_sig ? orig_fp_verify_sig(self, cmd, sig, data, err) : NO;
}

static BOOL (*orig_fp_verify_prime)(id, SEL, id, NSError *__autoreleasing *);
static BOOL hook_fp_verify_prime(id self, SEL cmd, id sig, NSError *__autoreleasing *err) {
    if (objc_getAssociatedObject(self, kFpStubKey)) {
        if (err) *err = nil;
        return YES;
    }
    return orig_fp_verify_prime ? orig_fp_verify_prime(self, cmd, sig, err) : NO;
}

static id (*orig_ssv_sig_err)(id, SEL, id, NSError *__autoreleasing *);
static id hook_ssv_sig_err(id self, SEL cmd, id data, NSError *__autoreleasing *err) {
    NSData *sig = sapd_sign(data);
    if (sig.length > 0) { if (err) *err = nil; return sig; }
    return orig_ssv_sig_err ? orig_ssv_sig_err(self, cmd, data, err) : nil;
}

static id (*orig_ssv_isig_err)(id, SEL, id, NSError *__autoreleasing *);
static id hook_ssv_isig_err(id self, SEL cmd, id data, NSError *__autoreleasing *err) {
    NSData *sig = sapd_sign(data);
    if (sig.length > 0) { if (err) *err = nil; return sig; }
    return orig_ssv_isig_err ? orig_ssv_isig_err(self, cmd, data, err) : nil;
}

static void (*orig_ssv_sign_comp)(id, SEL, id, void (^)(NSData *, NSError *));
static void hook_ssv_sign_comp(id self, SEL cmd, id data, void (^completion)(NSData *, NSError *)) {
    if (completion && [data isKindOfClass:NSData.class]) {
        void (^cb)(NSData *, NSError *) = [completion copy];
        NSData *copy = [data copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                NSData *sig = sapd_sign(copy);
                cb(sig, nil);
            }
        });
        return;
    }
    if (orig_ssv_sign_comp) orig_ssv_sign_comp(self, cmd, data, completion);
}

static BOOL hook_ssv_primed(id self, SEL cmd) { (void)self; (void)cmd; return YES; }

static void hook_ssv_sub_enum(id self, SEL cmd, id blk) { (void)self; (void)cmd; (void)blk; }
static id hook_ssv_sub_status(id self, SEL cmd, unsigned long long uid) { (void)self; (void)cmd; (void)uid; return nil; }
static BOOL hook_ssv_sub_fail1(id self, SEL cmd, NSError *__autoreleasing *err) {
    (void)self; (void)cmd;
    if (err) *err = [NSError errorWithDomain:@"SSErrorDomain" code:100 userInfo:nil];
    return NO;
}
static BOOL hook_ssv_sub_fail2(id self, SEL cmd, id a, NSError *__autoreleasing *err) {
    (void)self; (void)cmd; (void)a;
    if (err) *err = [NSError errorWithDomain:@"SSErrorDomain" code:100 userInfo:nil];
    return NO;
}
static BOOL hook_ssv_sub_fail3(id self, SEL cmd, id a, id b, NSError *__autoreleasing *err) {
    (void)self; (void)cmd; (void)a; (void)b;
    if (err) *err = [NSError errorWithDomain:@"SSErrorDomain" code:100 userInfo:nil];
    return NO;
}
static BOOL hook_ssv_sub_gen_bag(id self, SEL cmd, unsigned long long uid, unsigned int txType, id mid,
                                 NSData *__autoreleasing *outBag, NSError *__autoreleasing *err) {
    (void)self; (void)cmd; (void)uid; (void)txType; (void)mid;
    if (outBag) *outBag = nil;
    if (err) *err = [NSError errorWithDomain:@"SSErrorDomain" code:100 userInfo:nil];
    return NO;
}
static uint32_t hook_fp_ctx_unavailable(id self, SEL cmd, NSError *__autoreleasing *err) {
    (void)self; (void)cmd;
    if (err) *err = [NSError errorWithDomain:@"AMSErrorDomain" code:12 userInfo:nil];
    return 0u;
}
__attribute__((ns_returns_retained))
static id hook_ssv_sap_ctx_init(__attribute__((ns_consumed)) id self, SEL cmd, NSInteger ver) {
    (void)self; (void)cmd; (void)ver;
    return nil;
}

static uint64_t parse_u64_id(id obj) {
    if ([obj isKindOfClass:NSNumber.class]) return [(NSNumber *)obj unsignedLongLongValue];
    if ([obj isKindOfClass:NSString.class]) return strtoull([(NSString *)obj UTF8String], NULL, 10);
    return 0ULL;
}

static NSData *fetch_kbsync_for_acct(id acctID) {
    uint64_t dsid = parse_u64_id(acctID);
    if (dsid == 0ULL) {
        store_console_log("kbsync skip dsid=0");
        return nil;
    }
    char path[96];
    snprintf(path, sizeof(path), "/v1/kbsync?dsid=%llu", (unsigned long long)dsid);
    long st = 0;
    NSDictionary *dict = fetch_json_dict("GET", path, NULL, nil, &st);
    NSString *b64 = [dict[@"kbsync"] isKindOfClass:NSString.class] ? dict[@"kbsync"] : nil;
    if (st != 200 || !b64.length) {
        os_log(OS_LOG_DEFAULT, "NABU STORE16 kbsync failed st=%{public}ld", st);
        store_console_log("kbsync failed st=%ld", st);
        return nil;
    }
    NSData *kb = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    if (kb.length > 0) {
        static _Atomic uint32_t s_kb_cnt = 0;
        uint32_t c = atomic_fetch_add(&s_kb_cnt, 1u) + 1u;
        os_log(OS_LOG_DEFAULT, "NABU STORE16 kbsync ok=1 bytes=%{public}lu", (unsigned long)kb.length);
        if (c <= 6u || (c % 25u) == 0u) {
            store_console_log("kbsync ok=1 #%u bytes=%lu", c, (unsigned long)kb.length);
        }
    }
    return kb;
}

typedef id (*kb_sync_fn_t)(id, SEL, id, uint32_t, NSError *__autoreleasing *);
static kb_sync_fn_t orig_kb_sync_acct;
static kb_sync_fn_t orig_kb_sync_legacy;
static kb_sync_fn_t orig_kb_sync_str;

static id kb_sync_common(kb_sync_fn_t orig, id self, SEL cmd, id acctID, uint32_t txType, NSError *__autoreleasing *err) {
    NSData *kb = fetch_kbsync_for_acct(acctID);
    if (kb.length > 0) {
        if (err) *err = nil;
        return kb;
    }
    store_console_log("kbsync fallback tx=%u", txType);
    return orig ? orig(self, cmd, acctID, txType, err) : nil;
}
static id hook_kb_sync_acct(id self, SEL cmd, id a, uint32_t t, NSError *__autoreleasing *e) {
    return kb_sync_common(orig_kb_sync_acct, self, cmd, a, t, e);
}
static id hook_kb_sync_legacy(id self, SEL cmd, id a, uint32_t t, NSError *__autoreleasing *e) {
    return kb_sync_common(orig_kb_sync_legacy, self, cmd, a, t, e);
}
static id hook_kb_sync_str(id self, SEL cmd, id a, uint32_t t, NSError *__autoreleasing *e) {
    NSData *kb = fetch_kbsync_for_acct(a);
    if (kb.length > 0) {
        if (e) *e = nil;
        return [kb base64EncodedStringWithOptions:0];
    }
    store_console_log("kbsync-str fallback tx=%u", t);
    return orig_kb_sync_str ? orig_kb_sync_str(self, cmd, a, t, e) : nil;
}
static BOOL hook_kb_import(id self, SEL cmd, id data, NSError *__autoreleasing *err) {
    (void)self; (void)cmd; (void)data;
    if (err) *err = nil;
    return YES;
}

static BOOL is_thinning_hdr(id k) {
    if (![k isKindOfClass:NSString.class]) return NO;
    NSString *low = [(NSString *)k lowercaseString];
    return [low hasPrefix:@"x-apple-ta-"] ||
           [low hasPrefix:@"x-apple-thinning"] ||
           [low hasPrefix:@"x-apple-asset-thinning"] ||
           [low isEqual:@"x-apple-asset-version"] ||
           [low isEqual:@"x-apple-hardware-model"];
}

static id (*orig_ams_encode_purchase)(id, SEL);
static id hook_ams_encode_purchase(id self, SEL cmd) {
    if (strcmp(getprogname(), "appstored") == 0 && self && [self respondsToSelector:sel_registerName("purchaseInfo")]) {
        id info = ((id(*)(id, SEL))objc_msgSend)(self, sel_registerName("purchaseInfo"));
        if (info && [info respondsToSelector:sel_registerName("additionalHeaders")] &&
            [info respondsToSelector:sel_registerName("setAdditionalHeaders:")]) {
            id ahObj = ((id(*)(id, SEL))objc_msgSend)(info, sel_registerName("additionalHeaders"));
            if ([ahObj isKindOfClass:NSDictionary.class] && [(NSDictionary *)ahObj count] > 0) {
                NSDictionary *ah = (NSDictionary *)ahObj;
                NSMutableDictionary *cleanAh = [NSMutableDictionary dictionaryWithCapacity:ah.count];
                unsigned stripped = 0;
                for (id k in ah) {
                    if (is_thinning_hdr(k)) { stripped++; continue; }
                    cleanAh[k] = ah[k];
                }
                if (stripped > 0) {
                    ((void(*)(id, SEL, id))objc_msgSend)(info, sel_registerName("setAdditionalHeaders:"), cleanAh);
                    os_log(OS_LOG_DEFAULT, "NABU STORE16 stripped thinning headers count=%{public}u", stripped);
                }
            }
        }
    }
    return orig_ams_encode_purchase ? orig_ams_encode_purchase(self, cmd) : nil;
}

static id (*orig_fetch_media_token)(id, SEL);
static id hook_fetch_media_token(id self, SEL cmd) {
    if (!orig_fetch_media_token) return nil;
    id real = orig_fetch_media_token(self, cmd);
    if (strcmp(getprogname(), "accountsd") == 0) return real;
    Class mutCls = objc_getClass("AMSMutablePromise");
    id ours = mutCls ? [[mutCls alloc] init] : nil;
    if (!ours || !real || ![real respondsToSelector:sel_registerName("addFinishBlock:")]) return real;
    void (^fb)(id, id) = ^(id result, id error) {
        if (((BOOL(*)(id, SEL))objc_msgSend)(ours, sel_registerName("isFinished"))) return;
        if (result) {
            ((void(*)(id, SEL, id))objc_msgSend)(ours, sel_registerName("finishWithResult:"), result);
            return;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            id made = make_media_token();
            if (!made) {
                pthread_mutex_lock(&g_token_mu);
                if (g_api_token[0] == '\0') {
                    struct timespec rel = {6, 0};
                    pthread_cond_timedwait_relative_np(&g_token_cv, &g_token_mu, &rel);
                }
                pthread_mutex_unlock(&g_token_mu);
                made = make_media_token();
            }
            if (!((BOOL(*)(id, SEL))objc_msgSend)(ours, sel_registerName("isFinished"))) {
                if (made) {
                    os_log(OS_LOG_DEFAULT, "NABU STORE16 media-token fallback=1 proc=%{public}s", getprogname());
                    ((void(*)(id, SEL, id))objc_msgSend)(ours, sel_registerName("finishWithResult:"), made);
                } else if ([ours respondsToSelector:sel_registerName("finishWithError:")]) {
                    os_log(OS_LOG_DEFAULT, "NABU STORE16 media-token fallback=0 proc=%{public}s", getprogname());
                    NSError *fe = [error isKindOfClass:NSError.class] ? (NSError *)error
                        : [NSError errorWithDomain:@"AMSErrorDomain" code:301 userInfo:nil];
                    ((void(*)(id, SEL, id))objc_msgSend)(ours, sel_registerName("finishWithError:"), fe);
                }
            }
        });
    };
    ((void(*)(id, SEL, id))objc_msgSend)(real, sel_registerName("addFinishBlock:"), fb);
    return ours;
}

static id resolve_storefront_for_account(id account, id origVal, const char *src) {
    BOOL has_auth = NO;
    NSString *cur = store_current_storefront(&has_auth);
    NSString *clean = [origVal isKindOfClass:NSString.class] ? store_clean_storefront((NSString *)origVal) : nil;
    uint64_t dsid = extract_dsid(account);
    if (clean.length) {
        if (dsid > 0ULL && dsid != UINT64_MAX && dsid != (UINT64_MAX - 1ULL)) {
            store_record_storefront(clean, YES, src);
            return origVal;
        }
        if (has_auth && [clean isEqualToString:kFallbackStorefront] && ![cur isEqualToString:kFallbackStorefront]) {
            return cur;
        }
        return origVal;
    }
    return cur;
}

static id resolve_bag_storefront(id origVal) {
    BOOL has_auth = NO;
    NSString *cur = store_current_storefront(&has_auth);
    NSString *clean = [origVal isKindOfClass:NSString.class] ? store_clean_storefront((NSString *)origVal) : nil;
    if (clean.length) {
        if (has_auth && [clean isEqualToString:kFallbackStorefront] && ![cur isEqualToString:kFallbackStorefront]) {
            return cur;
        }
        return origVal;
    }
    return cur;
}

static id (*orig_sf_0)(id, SEL);
static id hook_sf_0(id self, SEL cmd) {
    id v = orig_sf_0 ? orig_sf_0(self, cmd) : nil;
    return resolve_storefront_for_account(self, v, "acct");
}
static id (*orig_sf_1)(id, SEL, id);
static id hook_sf_1(id self, SEL cmd, id a) {
    id v = orig_sf_1 ? orig_sf_1(self, cmd, a) : nil;
    return resolve_storefront_for_account(self, v, "acct-media");
}
static id (*orig_sf_2)(id, SEL);
static id hook_sf_2(id self, SEL cmd) {
    id v = orig_sf_2 ? orig_sf_2(self, cmd) : nil;
    return resolve_bag_storefront(v);
}
static id (*orig_sf_bag_fixed)(id, SEL, id);
static id hook_sf_bag_fixed(id self, SEL cmd, id a) {
    id v = orig_sf_bag_fixed ? orig_sf_bag_fixed(self, cmd, a) : nil;
    return resolve_bag_storefront(v);
}
static id (*orig_sf_bag_active)(id, SEL, id);
static id hook_sf_bag_active(id self, SEL cmd, id a) {
    id v = orig_sf_bag_active ? orig_sf_bag_active(self, cmd, a) : nil;
    return resolve_bag_storefront(v);
}

static id (*orig_acct_for_media)(id, SEL, id, BOOL);
static id hook_acct_for_media(id self, SEL cmd, id mediaType, BOOL updateSf) {
    (void)updateSf;
    return orig_acct_for_media ? orig_acct_for_media(self, cmd, mediaType, NO) : nil;
}
static id (*orig_update_sf)(id, SEL, id);
static id hook_update_sf(id self, SEL cmd, id account) {
    if (account && [account respondsToSelector:sel_registerName("ams_storefront")]) {
        id sf = ((id(*)(id, SEL))objc_msgSend)(account, sel_registerName("ams_storefront"));
        if ([sf isKindOfClass:NSString.class] && extract_dsid(account) > 0ULL) {
            store_record_storefront((NSString *)sf, YES, "update-local");
        }
    }
    Class bpCls = objc_getClass("AMSBinaryPromise");
    if (bpCls) return ((id(*)(id, SEL))objc_msgSend)((id)bpCls, sel_registerName("promiseWithSuccess"));
    return orig_update_sf ? orig_update_sf(self, cmd, account) : nil;
}

static void apply_req_flags(id req, NSURL *url) {
    if (!req) return;
    SEL sso = sel_registerName("set_preventsAppSSO:");
    if ([req respondsToSelector:sso]) ((void(*)(id, SEL, BOOL))objc_msgSend)(req, sso, YES);
    NSString *host = url.host;
    if (host && ([host containsString:@"amp-api"] || [host containsString:@"mzstatic.com"])) {
        SEL h3 = sel_registerName("setAssumesHTTP3Capable:");
        if ([req respondsToSelector:h3]) ((void(*)(id, SEL, BOOL))objc_msgSend)(req, h3, NO);
    }
}

typedef id (*mreq_init_fn)(__attribute__((ns_consumed)) id, SEL, NSURL *, NSURLRequestCachePolicy, NSTimeInterval) __attribute__((ns_returns_retained));
static mreq_init_fn orig_mreq_init;
__attribute__((ns_returns_retained))
static id hook_mreq_init(__attribute__((ns_consumed)) id self, SEL cmd, NSURL *url, NSURLRequestCachePolicy pol, NSTimeInterval to) {
    id r = orig_mreq_init ? orig_mreq_init(self, cmd, url, pol, to) : nil;
    apply_req_flags(r, url);
    return r;
}

static void (*orig_mreq_seturl)(id, SEL, NSURL *);
static void hook_mreq_seturl(id self, SEL cmd, NSURL *url) {
    if (orig_mreq_seturl) orig_mreq_seturl(self, cmd, url);
    apply_req_flags(self, url);
}

static BOOL hook_no_bool(id self, SEL cmd) { (void)self; (void)cmd; return NO; }
static BOOL hook_no_bool_arg(id self, SEL cmd, id arg) { (void)self; (void)cmd; (void)arg; return NO; }
static long hook_no_long(id self, SEL cmd) { (void)self; (void)cmd; return 0L; }

static NSString *const kMacAppStoreUA = @"MacAppStore/3.0 TestFlight/4.4.0 (Macintosh; OS X 13.1; 22C65) AppleWebKit/8614.3.7.1.5 AMS/1 (dt:1)";

static BOOL store_want_auth_rewrite(void) {
    FILE *f = fopen("/private/var/nabu_auth/store_auth_native", "r");
    if (!f) return YES;
    int ch = fgetc(f);
    fclose(f);
    return ch != '0';
}

static pthread_mutex_t g_meta_mu = PTHREAD_MUTEX_INITIALIZER;
static NSString *g_cached_store_guid = nil;
static NSString *g_cached_md_lu = nil;

static void store_fetch_local_meta(NSString **guid_out, NSString **lu_out) {
    pthread_mutex_lock(&g_meta_mu);
    NSString *sg = g_cached_store_guid;
    NSString *lu = g_cached_md_lu;
    pthread_mutex_unlock(&g_meta_mu);
    if (!sg.length || !lu.length) {
        long st = 0;
        NSDictionary *h = fetch_json_dict("GET", "/v1/headers", NULL, nil, &st);
        if (h) {
            NSString *ng = [h[@"X-Munch-Store-GUID"] isKindOfClass:NSString.class] ? h[@"X-Munch-Store-GUID"] : nil;
            NSString *nl = [h[@"X-Apple-I-MD-LU"] isKindOfClass:NSString.class] ? h[@"X-Apple-I-MD-LU"] : nil;
            pthread_mutex_lock(&g_meta_mu);
            if (!g_cached_store_guid.length && ng.length) g_cached_store_guid = [ng copy];
            if (!g_cached_md_lu.length && nl.length) g_cached_md_lu = [nl copy];
            sg = g_cached_store_guid;
            lu = g_cached_md_lu;
            pthread_mutex_unlock(&g_meta_mu);
        }
    }
    if (guid_out) *guid_out = sg;
    if (lu_out) *lu_out = lu;
}

static NSString *store_cached_guid(void) {
    NSString *sg = nil;
    store_fetch_local_meta(&sg, NULL);
    return sg.length ? sg : nil;
}

enum {
    STORE_REQ_OTHER = 0,
    STORE_REQ_AUTH = 1,
    STORE_REQ_BUY = 2,
    STORE_REQ_DAAP = 3,
};

static void maybe_fix_storefront_header(NSMutableURLRequest *m) {
    BOOL has_auth = NO;
    NSString *cur = store_current_storefront(&has_auth);
    if (!has_auth || [cur isEqualToString:kFallbackStorefront]) return;
    NSString *existing = [m valueForHTTPHeaderField:@"X-Apple-Store-Front"];
    NSString *clean = store_clean_storefront(existing);
    if (clean.length && [clean isEqualToString:kFallbackStorefront]) {
        [m setValue:cur forHTTPHeaderField:@"X-Apple-Store-Front"];
    }
}

static NSURLRequest *rewrite_store_request_if_needed(NSURLRequest *req, int *kind_out) {
    if (kind_out) *kind_out = STORE_REQ_OTHER;
    if (!req || ![req isKindOfClass:NSURLRequest.class]) return req;
    NSURL *u = req.URL;
    NSString *host = u.host.lowercaseString;
    NSString *path = u.path ?: @"";
    if (!u || !host.length) return req;
    if ([host isEqualToString:@"auth.itunes.apple.com"]) {
        if (kind_out) *kind_out = STORE_REQ_AUTH;
        if (store_want_auth_rewrite() && [req.HTTPMethod isEqualToString:@"POST"] &&
            [path isEqualToString:@"/auth/v1/native"]) {
            NSURLComponents *c = [NSURLComponents componentsWithURL:u resolvingAgainstBaseURL:NO];
            NSURL *nu = nil;
            if (c) {
                c.path = @"/auth/v1/native/fast";
                nu = c.URL;
            }
            if (nu) {
                NSMutableURLRequest *m = [req mutableCopy];
                m.URL = nu;
                [m setValue:kMacAppStoreUA forHTTPHeaderField:@"User-Agent"];
                NSString *lu = nil;
                store_fetch_local_meta(NULL, &lu);
                if (lu.length) [m setValue:lu forHTTPHeaderField:@"X-Apple-I-MD-LU"];
                maybe_fix_storefront_header(m);
                os_log(OS_LOG_DEFAULT, "NABU STORE16 auth-rewrite fast=1 ua=dt1 lu=%{public}d proc=%{public}s",
                       lu.length > 0 ? 1 : 0, getprogname());
                return m;
            }
        }
        return req;
    }
    BOOL is_buy_host = [host isEqualToString:@"buy.itunes.apple.com"] ||
                       [host hasSuffix:@"-buy.itunes.apple.com"] ||
                       [host isEqualToString:@"buylite.itunes.apple.com"] ||
                       [host hasSuffix:@"-buylite.itunes.apple.com"];
    if (is_buy_host && [req.HTTPMethod isEqualToString:@"POST"] &&
        ([path isEqualToString:@"/WebObjects/MZBuy.woa/wa/buyProduct"] ||
         [path isEqualToString:@"/WebObjects/MZFinance.woa/wa/buyProduct"] ||
         [path isEqualToString:@"/buy/v1/confirmBuy"])) {
        if (kind_out) *kind_out = STORE_REQ_BUY;
        if (store_want_auth_rewrite()) {
            NSMutableURLRequest *m = [req mutableCopy];
            BOOL already = [[m valueForHTTPHeaderField:@"User-Agent"] isEqualToString:kMacAppStoreUA];
            [m setValue:kMacAppStoreUA forHTTPHeaderField:@"User-Agent"];
            NSDictionary *hdrs = m.allHTTPHeaderFields;
            unsigned stripped = 0;
            for (id k in hdrs) {
                if (is_thinning_hdr(k)) {
                    [m setValue:nil forHTTPHeaderField:(NSString *)k];
                    stripped++;
                }
            }
            maybe_fix_storefront_header(m);
            if (!already || stripped > 0) {
                NSString *sf = [m valueForHTTPHeaderField:@"X-Apple-Store-Front"] ?: @"none";
                os_log(OS_LOG_DEFAULT, "NABU STORE16 buy-rewrite ua=dt1 stripped=%{public}u proc=%{public}s",
                       stripped, getprogname());
                store_console_log("buy-req path=%s ua=dt1 stripped=%u sf=%s",
                                  path.UTF8String, stripped, sf.UTF8String);
            }
            return m;
        }
        return req;
    }
    if (([path rangeOfString:@"daap" options:NSCaseInsensitiveSearch].location != NSNotFound) ||
        ([path rangeOfString:@"purchase-history" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
        if (kind_out) *kind_out = STORE_REQ_DAAP;
        NSMutableURLRequest *m = [req mutableCopy];
        maybe_fix_storefront_header(m);
        return m;
    }
    if ([host containsString:@"apple.com"]) {
        NSString *existing = [req valueForHTTPHeaderField:@"X-Apple-Store-Front"];
        BOOL has_auth = NO;
        NSString *cur = store_current_storefront(&has_auth);
        if (has_auth && existing.length && [store_clean_storefront(existing) isEqualToString:kFallbackStorefront] &&
            ![cur isEqualToString:kFallbackStorefront]) {
            NSMutableURLRequest *m = [req mutableCopy];
            [m setValue:cur forHTTPHeaderField:@"X-Apple-Store-Front"];
            return m;
        }
    }
    return req;
}

static NSString *hook_dt1_string(id self, SEL cmd) {
    (void)self; (void)cmd;
    return @"dt:1";
}
static id (*orig_ams_device_guid)(id, SEL);
static id hook_ams_device_guid(id self, SEL cmd) {
    NSString *sg = store_cached_guid();
    if (sg) return sg;
    return orig_ams_device_guid ? orig_ams_device_guid(self, cmd) : nil;
}
static id (*orig_ams_unique_id)(id, SEL);
static id hook_ams_unique_id(id self, SEL cmd) {
    NSString *sg = store_cached_guid();
    if (sg) return sg;
    return orig_ams_unique_id ? orig_ams_unique_id(self, cmd) : nil;
}
static id (*orig_ss_unique_id)(id, SEL);
static id hook_ss_unique_id(id self, SEL cmd) {
    NSString *sg = store_cached_guid();
    if (sg) return sg;
    return orig_ss_unique_id ? orig_ss_unique_id(self, cmd) : nil;
}

static NSString *response_header_ci(NSHTTPURLResponse *hr, NSString *name) {
    if (![hr isKindOfClass:NSHTTPURLResponse.class]) return nil;
    for (id k in hr.allHeaderFields) {
        if ([k isKindOfClass:NSString.class] && [(NSString *)k caseInsensitiveCompare:name] == NSOrderedSame) {
            id v = hr.allHeaderFields[k];
            if ([v isKindOfClass:NSString.class]) return (NSString *)v;
        }
    }
    return nil;
}

static void inspect_store_result(id result, NSError *err, int req_kind, NSURL *req_url) {
    static _Atomic uintptr_t s_last_res = 0;
    static pthread_mutex_t s_nil_mu = PTHREAD_MUTEX_INITIALIZER;
    static int s_last_nil_kind = -1;
    static long s_last_nil_code = 0;
    static int64_t s_last_nil_ms = 0;
    if (result) {
        uintptr_t cur = (uintptr_t)(__bridge void *)result;
        if (atomic_exchange(&s_last_res, cur) == cur) return;
    } else if (err) {
        int64_t now = store_monotonic_ms();
        pthread_mutex_lock(&s_nil_mu);
        BOOL dup = (s_last_nil_kind == req_kind && s_last_nil_code == (long)err.code &&
                    (now - s_last_nil_ms) < 2000LL);
        s_last_nil_kind = req_kind;
        s_last_nil_code = (long)err.code;
        s_last_nil_ms = now;
        pthread_mutex_unlock(&s_nil_mu);
        if (dup) return;
    }
    NSString *errDomain = err.domain ?: @"";
    id amsStatus = err.userInfo[@"AMSStatusCode"];
    id amsSrvCode = err.userInfo[@"AMSServerErrorCode"];
    NSString *amsDesc = [err.userInfo[@"AMSDescription"] isKindOfClass:NSString.class]
        ? [err.userInfo[@"AMSDescription"] substringToIndex:MIN([(NSString *)err.userInfo[@"AMSDescription"] length], (NSUInteger)64)]
        : @"";
    NSData *data = (result && [result respondsToSelector:sel_registerName("data")])
        ? ((id(*)(id, SEL))objc_msgSend)(result, sel_registerName("data")) : nil;
    NSURLResponse *resp = (result && [result respondsToSelector:sel_registerName("response")])
        ? ((id(*)(id, SEL))objc_msgSend)(result, sel_registerName("response")) : nil;
    NSURL *u = resp.URL ?: req_url;
    NSString *host = u.host.lowercaseString ?: @"";
    NSString *path = u.path ?: @"";
    NSString *us = u.absoluteString ?: @"";
    if (req_kind == STORE_REQ_OTHER) {
        if ([host isEqualToString:@"auth.itunes.apple.com"]) {
            req_kind = STORE_REQ_AUTH;
        } else if (([host isEqualToString:@"buy.itunes.apple.com"] || [host hasSuffix:@"-buy.itunes.apple.com"] ||
                    [host isEqualToString:@"buylite.itunes.apple.com"] || [host hasSuffix:@"-buylite.itunes.apple.com"]) &&
                   ([path isEqualToString:@"/WebObjects/MZBuy.woa/wa/buyProduct"] ||
                    [path isEqualToString:@"/WebObjects/MZFinance.woa/wa/buyProduct"] ||
                    [path isEqualToString:@"/buy/v1/confirmBuy"])) {
            req_kind = STORE_REQ_BUY;
        } else if ([path rangeOfString:@"daap" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                   [path rangeOfString:@"purchase-history" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            req_kind = STORE_REQ_DAAP;
        }
    }
    if (strcmp(getprogname(), "accountsd") != 0 &&
        ([us containsString:@"apiToken"] || [us containsString:@"token"])) {
        capture_api_token(data);
    }
    NSHTTPURLResponse *hr = [resp isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)resp : nil;
    long st = hr ? (long)hr.statusCode : 0L;
    NSString *hdrSf = response_header_ci(hr, @"x-set-apple-store-front");
    if (hdrSf.length) {
        BOOL authoritative = (req_kind == STORE_REQ_AUTH || req_kind == STORE_REQ_BUY || req_kind == STORE_REQ_DAAP);
        store_record_storefront(hdrSf, authoritative, authoritative ? "hdr-auth" : "hdr-bag");
    }
    if (req_kind == STORE_REQ_AUTH) {
        NSString *ft = @"none";
        int has_dsid = 0, has_pwd_tok = 0, has_dialog = 0, has_sf = hdrSf.length > 0 ? 1 : 0;
        if ([data isKindOfClass:NSData.class] && data.length > 0 && data.length < 262144) {
            id obj = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
            if (!obj) obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if ([obj isKindOfClass:NSDictionary.class]) {
                NSDictionary *dict = (NSDictionary *)obj;
                id v = dict[@"failureType"];
                if (v) ft = [[v description] substringToIndex:MIN([[v description] length], (NSUInteger)32)];
                has_dsid = (dict[@"dsPersonId"] != nil);
                has_pwd_tok = (dict[@"passwordToken"] != nil);
                has_dialog = (dict[@"dialog"] != nil);
                id sfVal = dict[@"storeFront"] ?: dict[@"storefront"];
                if ([sfVal isKindOfClass:NSString.class] && [(NSString *)sfVal length] > 0) {
                    has_sf = 1;
                    store_record_storefront((NSString *)sfVal, YES, "auth-body");
                }
            }
        }
        os_log(OS_LOG_DEFAULT, "NABU STORE16 auth-resp status=%{public}ld bytes=%{public}lu err=%{public}ld failure=%{public}s has_dsid=%{public}d has_pwd_tok=%{public}d has_sf=%{public}d has_dialog=%{public}d",
               st, (unsigned long)([data isKindOfClass:NSData.class] ? data.length : 0UL), (long)err.code,
               ft.UTF8String ?: "none", has_dsid, has_pwd_tok, has_sf, has_dialog);
        store_console_log("auth-resp st=%ld bytes=%lu err=%ld fail=%s dsid=%d tok=%d sf=%d dlg=%d",
                          st, (unsigned long)([data isKindOfClass:NSData.class] ? data.length : 0UL), (long)err.code,
                          ft.UTF8String ?: "none", has_dsid, has_pwd_tok, has_sf, has_dialog);
    } else if (req_kind == STORE_REQ_BUY) {
        NSString *ft = @"none";
        unsigned long songs = 0;
        int has_dialog = 0, has_keybag = 0;
        if ([data isKindOfClass:NSData.class] && data.length > 0 && data.length < 524288) {
            id obj = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
            if (!obj) obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if ([obj isKindOfClass:NSDictionary.class]) {
                NSDictionary *dict = (NSDictionary *)obj;
                id v = dict[@"failureType"];
                if (v) ft = [[v description] substringToIndex:MIN([[v description] length], (NSUInteger)32)];
                id sl = dict[@"songList"];
                if ([sl isKindOfClass:NSArray.class]) songs = (unsigned long)[(NSArray *)sl count];
                has_dialog = (dict[@"dialog"] != nil);
                has_keybag = (dict[@"keybag"] != nil);
                id sfVal = dict[@"storeFront"] ?: dict[@"storefront"];
                if ([sfVal isKindOfClass:NSString.class] && [(NSString *)sfVal length] > 0) {
                    store_record_storefront((NSString *)sfVal, YES, "buy-body");
                }
            }
        }
        os_log(OS_LOG_DEFAULT, "NABU STORE16 buy-resp status=%{public}ld bytes=%{public}lu err=%{public}ld failure=%{public}s songs=%{public}lu dlg=%{public}d kb=%{public}d",
               st, (unsigned long)([data isKindOfClass:NSData.class] ? data.length : 0UL), (long)err.code,
               ft.UTF8String ?: "none", songs, has_dialog, has_keybag);
        store_console_log("buy-resp st=%ld bytes=%lu err=%s:%ld ast=%s srv=%s fail=%s songs=%lu dlg=%d kb=%d%s%s",
                          st, (unsigned long)([data isKindOfClass:NSData.class] ? data.length : 0UL),
                          errDomain.UTF8String, (long)err.code,
                          amsStatus ? [[amsStatus description] UTF8String] : "-",
                          amsSrvCode ? [[amsSrvCode description] UTF8String] : "-",
                          ft.UTF8String ?: "none", songs, has_dialog, has_keybag,
                          amsDesc.length ? " desc=" : "", amsDesc.length ? amsDesc.UTF8String : "");
    } else if (req_kind == STORE_REQ_DAAP) {
        static _Atomic uint32_t s_daap_cnt = 0;
        uint32_t c = atomic_fetch_add(&s_daap_cnt, 1u) + 1u;
        if (c <= 10u || st != 200 || err != nil) {
            store_console_log("daap-resp #%u path=%s st=%ld bytes=%lu err=%ld",
                              c, path.UTF8String, st,
                              (unsigned long)([data isKindOfClass:NSData.class] ? data.length : 0UL),
                              (long)err.code);
        }
    }
}

static const void *kSynthDataKey = &kSynthDataKey;
static const void *kSynthObjKey = &kSynthObjKey;

static NSData *(*orig_urlres_data)(id, SEL);
static NSData *hook_urlres_data(id self, SEL cmd) {
    NSData *ov = objc_getAssociatedObject(self, kSynthDataKey);
    if (ov) return ov;
    return orig_urlres_data ? orig_urlres_data(self, cmd) : nil;
}

static id (*orig_urlres_object)(id, SEL);
static id hook_urlres_object(id self, SEL cmd) {
    id ov = objc_getAssociatedObject(self, kSynthObjKey);
    if (ov) return ov;
    return orig_urlres_object ? orig_urlres_object(self, cmd) : nil;
}

static NSData *extract_cfg_auth_payload(NSURLRequest *req) {
    if (!req || !req.HTTPBody.length) return nil;
    id obj = [NSPropertyListSerialization propertyListWithData:req.HTTPBody options:0 format:NULL error:NULL];
    if (![obj isKindOfClass:NSDictionary.class]) {
        obj = [NSJSONSerialization JSONObjectWithData:req.HTTPBody options:0 error:NULL];
    }
    if (![obj isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *d = (NSDictionary *)obj;
    NSString *email = [d[@"appleId"] isKindOfClass:NSString.class] ? d[@"appleId"] : nil;
    NSString *pass = [d[@"password"] isKindOfClass:NSString.class] ? d[@"password"] : nil;
    if (!email.length || !pass.length) return nil;
    return [NSJSONSerialization dataWithJSONObject:@{ @"email": email, @"password": pass } options:0 error:nil];
}

static void schedule_cfg_bootstrap(NSData *jbody) {
    if (!jbody.length) return;
    NSData *copy = [jbody copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            long sst = 0;
            NSDictionary *s = fetch_json_dict("GET", "/v1/configurator/status", NULL, nil, &sst);
            if (sst == 200 && [s[@"authenticated"] boolValue]) return;
            long st = 0;
            (void)loopback_http_port_to(6969, "POST", "/v1/configurator/auth", "application/json", copy, &st, 25);
            store_console_log("cfg-auth bootstrap st=%ld", st);
        }
    });
}

static uint64_t parse_buy_item_id(NSURLRequest *req) {
    if (!req || !req.HTTPBody.length) return 0ULL;
    id obj = [NSPropertyListSerialization propertyListWithData:req.HTTPBody options:0 format:NULL error:NULL];
    if ([obj isKindOfClass:NSDictionary.class]) {
        NSDictionary *d = (NSDictionary *)obj;
        uint64_t idv = parse_u64_id(d[@"salableAdamId"]);
        if (idv > 0ULL) return idv;
    }
    return 0ULL;
}

static NSData *try_cfg_acquire_for_task(id task, uint64_t *out_item) {
    NSURLRequest *req = (task && [task respondsToSelector:@selector(currentRequest)])
        ? ((id(*)(id, SEL))objc_msgSend)(task, @selector(currentRequest)) : nil;
    if (!req && task && [task respondsToSelector:@selector(originalRequest)]) {
        req = ((id(*)(id, SEL))objc_msgSend)(task, @selector(originalRequest));
    }
    uint64_t itemId = parse_buy_item_id(req);
    if (out_item) *out_item = itemId;
    if (itemId == 0ULL) return nil;
    BOOL has_auth = NO;
    NSString *sf = store_current_storefront(&has_auth);
    NSMutableDictionary *body = [NSMutableDictionary dictionaryWithDictionary:@{
        @"item_id": @(itemId),
        @"auto_purchase": @YES,
        @"storefront": sf ?: kFallbackStorefront,
    }];
    NSString *dsid = [req valueForHTTPHeaderField:@"X-Dsid"];
    if (dsid.length) body[@"dsid"] = dsid;
    NSString *xtok = [req valueForHTTPHeaderField:@"X-Token"];
    if (xtok.length) body[@"x_token"] = xtok;
    NSString *ck = [req valueForHTTPHeaderField:@"Cookie"];
    if (ck.length) body[@"cookie"] = ck;
    NSString *host = req.URL.host;
    if (host.length) body[@"pod"] = host;
    NSData *jbody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    if (!jbody.length) return nil;
    long st = 0;
    NSData *plist = loopback_http_port_to(6969, "POST", "/v1/configurator/acquire", "application/json", jbody, &st, 30);
    store_console_log("cfg-acquire item=%llu st=%ld bytes=%lu", (unsigned long long)itemId, st, (unsigned long)plist.length);
    if (st != 200 || !plist.length) return nil;
    id parsed = [NSPropertyListSerialization propertyListWithData:plist options:0 format:NULL error:NULL];
    if (![parsed isKindOfClass:NSDictionary.class]) return nil;
    NSArray *sl = ((NSDictionary *)parsed)[@"songList"];
    return ([sl isKindOfClass:NSArray.class] && sl.count > 0) ? plist : nil;
}

static void (*orig_purchase_proto_handle)(id, SEL, id, id, id, id);
static void hook_purchase_proto_handle(id self, SEL cmd, id task, id metrics, id decodedObj, id completion) {
    NSURLRequest *req = (task && [task respondsToSelector:@selector(currentRequest)])
        ? ((id(*)(id, SEL))objc_msgSend)(task, @selector(currentRequest)) : nil;
    NSString *path = req.URL.path ?: @"";
    BOOL is_buy = ([path isEqualToString:@"/WebObjects/MZBuy.woa/wa/buyProduct"] ||
                   [path isEqualToString:@"/WebObjects/MZFinance.woa/wa/buyProduct"] ||
                   [path isEqualToString:@"/buy/v1/confirmBuy"]);
    if (is_buy && [decodedObj isKindOfClass:NSDictionary.class]) {
        NSDictionary *d = (NSDictionary *)decodedObj;
        NSString *ft = d[@"failureType"] ? [d[@"failureType"] description] : @"";
        NSArray *sl = [d[@"songList"] isKindOfClass:NSArray.class] ? d[@"songList"] : nil;
        BOOL need_cfg = (sl.count == 0) &&
            ([ft isEqualToString:@"3050"] || [ft isEqualToString:@"3076"] ||
             [ft isEqualToString:@"3077"] || [ft isEqualToString:@"3103"] ||
             [ft isEqualToString:@"2072"] || [ft isEqualToString:@"9610"]);
        if (need_cfg) {
            uint64_t itemId = 0;
            NSData *plist = try_cfg_acquire_for_task(task, &itemId);
            if (plist.length) {
                id obj = [NSPropertyListSerialization propertyListWithData:plist options:0 format:NULL error:NULL];
                if ([obj isKindOfClass:NSDictionary.class]) {
                    store_console_log("buy-fallback cfg OK item=%llu orig_fail=%s", (unsigned long long)itemId, ft.UTF8String);
                    decodedObj = obj;
                    if (orig_purchase_proto_handle) {
                        orig_purchase_proto_handle(self, cmd, task, metrics, decodedObj, completion);
                        return;
                    }
                }
            }
        }
    }
    if (orig_purchase_proto_handle) orig_purchase_proto_handle(self, cmd, task, metrics, decodedObj, completion);
}

static void (*orig_ppt_dialog)(id, SEL, id, id, id, id);
static void hook_ppt_dialog(id self, SEL cmd, id req, id purchase, id queue, id completion) {
    NSArray *actions = (req && [req respondsToSelector:sel_registerName("buttonActions")])
        ? ((id(*)(id, SEL))objc_msgSend)(req, sel_registerName("buttonActions")) : nil;
    NSString *chosenId = nil;
    if ([actions isKindOfClass:NSArray.class]) {
        for (id act in actions) {
            NSString *title = [act respondsToSelector:sel_registerName("title")]
                ? ((id(*)(id, SEL))objc_msgSend)(act, sel_registerName("title")) : nil;
            NSString *aid = [act respondsToSelector:sel_registerName("identifier")]
                ? ((id(*)(id, SEL))objc_msgSend)(act, sel_registerName("identifier")) : nil;
            if ([title isKindOfClass:NSString.class] && [aid isKindOfClass:NSString.class] &&
                ([title rangeOfString:@"Always" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                 [title rangeOfString:@"Save Password" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                 [title rangeOfString:@"Selalu" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
                chosenId = aid;
                break;
            }
        }
    }
    if (chosenId.length && completion) {
        Class resCls = objc_getClass("AMSDialogResult");
        SEL initSel = sel_registerName("initWithOriginalRequest:selectedActionIdentifier:");
        if (resCls && [resCls instancesRespondToSelector:initSel]) {
            typedef id (*init2_fn_t)(__attribute__((ns_consumed)) id, SEL, id, id) __attribute__((ns_returns_retained));
            id raw = ((store_alloc_fn_t)objc_msgSend)((id)resCls, sel_registerName("alloc"));
            id dlgRes = raw ? ((init2_fn_t)objc_msgSend)(raw, initSel, req, chosenId) : nil;
            if (dlgRes) {
                void (^done)(id, id) = [(void (^)(id, id))completion copy];
                store_console_log("ppt-dialog auto-resolved");
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    done(dlgRes, nil);
                });
                return;
            }
        }
    }
    if (orig_ppt_dialog) orig_ppt_dialog(self, cmd, req, purchase, queue, completion);
}

static id (*orig_ams_dt_prom)(id, SEL, id);
static id hook_ams_dt_prom(id self, SEL cmd, id req) {
    int kind = STORE_REQ_OTHER;
    NSData *cfgAuthBody = nil;
    if ([req isKindOfClass:NSURLRequest.class] &&
        [[(NSURLRequest *)req URL].host.lowercaseString isEqualToString:@"auth.itunes.apple.com"] &&
        [[(NSURLRequest *)req URL].path isEqualToString:@"/auth/v1/native"]) {
        cfgAuthBody = extract_cfg_auth_payload((NSURLRequest *)req);
    }
    NSURLRequest *eff = rewrite_store_request_if_needed(req, &kind);
    NSURL *u = [eff respondsToSelector:@selector(URL)] ? ((NSURL *(*)(id, SEL))objc_msgSend)(eff, @selector(URL)) : nil;
    id p = orig_ams_dt_prom ? orig_ams_dt_prom(self, cmd, eff) : nil;
    if (p && [p respondsToSelector:sel_registerName("addFinishBlock:")]) {
        void (^fb)(id, id) = ^(id r, id e) {
            NSError *err = [e isKindOfClass:NSError.class] ? (NSError *)e : nil;
            inspect_store_result(r, err, kind, u);
            if (cfgAuthBody && kind == STORE_REQ_AUTH && !err) {
                schedule_cfg_bootstrap(cfgAuthBody);
            }
        };
        ((void(*)(id, SEL, id))objc_msgSend)(p, sel_registerName("addFinishBlock:"), fb);
    }
    return p;
}

static id (*orig_ams_dt_pprom)(id, SEL, id);
static id hook_ams_dt_pprom(id self, SEL cmd, id reqProm) {
    id effProm = reqProm;
    if (reqProm && [reqProm respondsToSelector:sel_registerName("thenWithBlock:")]) {
        Class pCls = objc_getClass("AMSPromise");
        if (pCls) {
            id (^mapBlock)(id) = ^id(id req) {
                int kind = STORE_REQ_OTHER;
                NSURLRequest *eff = rewrite_store_request_if_needed(req, &kind);
                return ((id(*)(id, SEL, id))objc_msgSend)((id)pCls, sel_registerName("promiseWithResult:"), eff ?: req);
            };
            id mapped = ((id(*)(id, SEL, id))objc_msgSend)(reqProm, sel_registerName("thenWithBlock:"), mapBlock);
            if (mapped) effProm = mapped;
        }
    }
    id p = orig_ams_dt_pprom ? orig_ams_dt_pprom(self, cmd, effProm) : nil;
    if (p && [p respondsToSelector:sel_registerName("addFinishBlock:")]) {
        void (^fb)(id, id) = ^(id r, id e) {
            inspect_store_result(r, [e isKindOfClass:NSError.class] ? (NSError *)e : nil, STORE_REQ_OTHER, nil);
        };
        ((void(*)(id, SEL, id))objc_msgSend)(p, sel_registerName("addFinishBlock:"), fb);
    }
    return p;
}

static id (*orig_ams_dt_sp)(id, SEL, id, unsigned long long, void(^)(id, NSError *));
static id hook_ams_dt_sp(id self, SEL cmd, id req, unsigned long long sp, void(^comp)(id, NSError *)) {
    int kind = STORE_REQ_OTHER;
    NSURLRequest *eff = rewrite_store_request_if_needed(req, &kind);
    NSURL *u = [eff respondsToSelector:@selector(URL)] ? ((NSURL *(*)(id, SEL))objc_msgSend)(eff, @selector(URL)) : nil;
    if (comp) {
        void (^cb)(id, NSError *) = [comp copy];
        return orig_ams_dt_sp ? orig_ams_dt_sp(self, cmd, eff, sp, ^(id r, NSError *e) {
            inspect_store_result(r, e, kind, u);
            cb(r, e);
        }) : nil;
    }
    return orig_ams_dt_sp ? orig_ams_dt_sp(self, cmd, eff, sp, comp) : nil;
}

static id (*orig_ams_dt)(id, SEL, id, void(^)(id, NSError *));
static id hook_ams_dt(id self, SEL cmd, id req, void(^comp)(id, NSError *)) {
    int kind = STORE_REQ_OTHER;
    NSURLRequest *eff = rewrite_store_request_if_needed(req, &kind);
    NSURL *u = [eff respondsToSelector:@selector(URL)] ? ((NSURL *(*)(id, SEL))objc_msgSend)(eff, @selector(URL)) : nil;
    if (comp) {
        void (^cb)(id, NSError *) = [comp copy];
        return orig_ams_dt ? orig_ams_dt(self, cmd, eff, ^(id r, NSError *e) {
            inspect_store_result(r, e, kind, u);
            cb(r, e);
        }) : nil;
    }
    return orig_ams_dt ? orig_ams_dt(self, cmd, eff, comp) : nil;
}

static unsigned hook_method(const char *cls_name, const char *sel_name, BOOL is_class, IMP imp, IMP *orig_out) {
    Class cls = objc_getClass(cls_name);
    if (!cls) return 0;
    Method m = is_class ? class_getClassMethod(cls, sel_registerName(sel_name))
                        : class_getInstanceMethod(cls, sel_registerName(sel_name));
    if (!m) return 0;
    IMP prev = method_setImplementation(m, imp);
    if (orig_out) *orig_out = prev;
    return 1;
}

static atomic_bool g_ams_installed = false;
static void try_install_ams(void) {
    if (!objc_getClass("AMSAnisette")) return;
    if (atomic_exchange(&g_ams_installed, true)) return;
    unsigned n = 0;
    n += hook_method("AMSAnisette", "_headersForRequest:account:type:", YES, (IMP)hook_ams_ihdrs, (IMP *)&orig_ams_ihdrs);
    n += hook_method("AMSAnisette", "_handleActionName:actionData:account:type:bag:", YES, (IMP)hook_ams_action, (IMP *)&orig_ams_action);
    n += hook_method("AMSAnisette", "_eraseProvisioningForType:account:", YES, (IMP)hook_ams_erase, (IMP *)&orig_ams_erase);
    n += hook_method("AMSAnisette", "_syncMachineWithActionData:type:account:bag:", YES, (IMP)hook_ams_sync, (IMP *)&orig_ams_sync);
    n += hook_method("AMSAnisetteProvisionTask", "_startProvisioningWithOutputSessionID:error:", NO, (IMP)hook_prov_start, (IMP *)&orig_prov_start);
    n += hook_method("AMSAnisetteProvisionTask", "_processFinishProvisioningResult:sessionID:error:", NO, (IMP)hook_prov_finish, (IMP *)&orig_prov_finish);
    n += hook_method("AMSDefaults", "enableRemoteSecuritySigning", YES, (IMP)hook_no_bool, NULL);
    n += hook_method("AMSURLRequestEncoder", "enableRemoteSecuritySigning", NO, (IMP)hook_no_bool, NULL);
    n += hook_method("AMSDefaults", "reversePushEnabled", YES, (IMP)hook_no_long, NULL);
    n += hook_method("AMSURLProtocolHandler", "_shouldEnableReversePushForTask:", NO, (IMP)hook_no_bool_arg, NULL);
    n += hook_method("AMSURLSession", "dataTaskWithRequest:signpostID:completionHandler:", NO, (IMP)hook_ams_dt_sp, (IMP *)&orig_ams_dt_sp);
    n += hook_method("AMSURLSession", "dataTaskWithRequest:completionHandler:", NO, (IMP)hook_ams_dt, (IMP *)&orig_ams_dt);
    n += hook_method("AMSURLSession", "dataTaskPromiseWithRequest:", NO, (IMP)hook_ams_dt_prom, (IMP *)&orig_ams_dt_prom);
    n += hook_method("AMSURLSession", "dataTaskPromiseWithRequestPromise:", NO, (IMP)hook_ams_dt_pprom, (IMP *)&orig_ams_dt_pprom);
    n += hook_method("AMSMescalSession", "signData:bag:error:", NO, (IMP)hook_mescal_sess_sign, (IMP *)&orig_mescal_sess_sign);
    n += hook_method("AMSMescalSession", "signData:bag:", NO, (IMP)hook_mescal_sess_sign_promise, (IMP *)&orig_mescal_sess_sign_promise);
    n += hook_method("AMSMescal", "signatureFromData:type:bag:error:", YES, (IMP)hook_mescal_cls_sig, (IMP *)&orig_mescal_cls_sig);
    n += hook_method("AMSMescal", "signatureFromData:type:bagContract:error:", YES, (IMP)hook_mescal_cls_sig_contract, (IMP *)&orig_mescal_cls_sig_contract);
    n += hook_method("AMSMescal", "signatureFromData:type:bagContract:logKey:error:", YES, (IMP)hook_mescal_cls_sig_contract_lk, (IMP *)&orig_mescal_cls_sig_contract_lk);
    n += hook_method("AMSMescal", "signaturePromiseFromData:type:bag:", YES, (IMP)hook_mescal_cls_sig_promise, (IMP *)&orig_mescal_cls_sig_promise);
    n += hook_method("AMSMescalFairPlay", "initWithMescalType:error:", NO, (IMP)hook_fp_init_type, (IMP *)&orig_fp_init_type);
    n += hook_method("AMSMescalFairPlay", "signData:error:", NO, (IMP)hook_mescal_fp_sign, (IMP *)&orig_mescal_fp_sign);
    n += hook_method("AMSMescalFairPlay", "exchangeData:error:", NO, (IMP)hook_fp_exchange_data, (IMP *)&orig_fp_exchange_data);
    n += hook_method("AMSMescalFairPlay", "isComplete", NO, (IMP)hook_fp_is_complete, NULL);
    n += hook_method("AMSMescalFairPlay", "verifySignature:forData:error:", NO, (IMP)hook_fp_verify_sig, (IMP *)&orig_fp_verify_sig);
    n += hook_method("AMSMescalFairPlay", "verifyPrimeSignature:error:", NO, (IMP)hook_fp_verify_prime, (IMP *)&orig_fp_verify_prime);
    n += hook_method("AMSKeybag", "keybagSyncDataWithAccountID:transactionType:error:", NO, (IMP)hook_kb_sync_acct, (IMP *)&orig_kb_sync_acct);
    n += hook_method("AMSKeybag", "keybagSyncData:transactionType:outError:", NO, (IMP)hook_kb_sync_legacy, (IMP *)&orig_kb_sync_legacy);
    n += hook_method("AMSKeybag", "_keybagSyncStringForAccount:withTransactionType:error:", NO, (IMP)hook_kb_sync_str, (IMP *)&orig_kb_sync_str);
    n += hook_method("AMSURLResult", "data", NO, (IMP)hook_urlres_data, (IMP *)&orig_urlres_data);
    n += hook_method("AMSURLResult", "object", NO, (IMP)hook_urlres_object, (IMP *)&orig_urlres_object);
    n += hook_method("AMSPurchaseProtocolHandler", "handleCompletionWithTask:metrics:decodedObject:completionHandler:", NO, (IMP)hook_purchase_proto_handle, (IMP *)&orig_purchase_proto_handle);
    n += hook_method("PerformPurchaseTask", "handleDialogRequest:purchase:purchaseQueue:completion:", NO, (IMP)hook_ppt_dialog, (IMP *)&orig_ppt_dialog);
    n += hook_method("AMSKeybag", "importKeybagWithData:error:", NO, (IMP)hook_kb_import, NULL);
    n += hook_method("AMSKeybag", "importKeybagData:outError:", NO, (IMP)hook_kb_import, NULL);
    n += hook_method("AMSKeybag", "importDiversityBagWithData:error:", NO, (IMP)hook_kb_import, NULL);
    n += hook_method("AMSKeybag", "fairplayContextWithError:", NO, (IMP)hook_fp_ctx_unavailable, NULL);
    n += hook_method("AMSFairPlayContext", "fairplayContextIDWithError:", NO, (IMP)hook_fp_ctx_unavailable, NULL);
    if (strcmp(getprogname(), "accountsd") != 0) {
        n += hook_method("AMSMediaTokenService", "fetchMediaToken", NO, (IMP)hook_fetch_media_token, (IMP *)&orig_fetch_media_token);
        n += hook_method("ACAccount", "ams_storefront", NO, (IMP)hook_sf_0, (IMP *)&orig_sf_0);
        n += hook_method("ACAccount", "ams_storefrontForMediaType:", NO, (IMP)hook_sf_1, (IMP *)&orig_sf_1);
        n += hook_method("AMSBagNetworkDataSource", "cachedStorefront", NO, (IMP)hook_sf_2, (IMP *)&orig_sf_2);
        n += hook_method("AMSBagFixedAccountProvider", "bagStorefrontForAccountMediaType:", NO, (IMP)hook_sf_bag_fixed, (IMP *)&orig_sf_bag_fixed);
        n += hook_method("AMSBagActiveAccountProvider", "bagStorefrontForAccountMediaType:", NO, (IMP)hook_sf_bag_active, (IMP *)&orig_sf_bag_active);
        n += hook_method("ACAccountStore", "_ams_localiTunesAccountForAccountMediaType:updateStorefront:", NO, (IMP)hook_acct_for_media, (IMP *)&orig_acct_for_media);
        n += hook_method("ACAccountStore", "_updateStorefrontInLocalAccount:", NO, (IMP)hook_update_sf, (IMP *)&orig_update_sf);
        n += hook_method("AMSPurchaseRequestEncoder", "encodeRequest", NO, (IMP)hook_ams_encode_purchase, (IMP *)&orig_ams_encode_purchase);
        n += hook_method("NSMutableURLRequest", "initWithURL:cachePolicy:timeoutInterval:", NO, (IMP)hook_mreq_init, (IMP *)&orig_mreq_init);
        n += hook_method("NSMutableURLRequest", "setURL:", NO, (IMP)hook_mreq_seturl, (IMP *)&orig_mreq_seturl);
    }
    n += hook_method("AMSUserAgent", "_sharedComponentFairPlayDeviceType", NO, (IMP)hook_dt1_string, NULL);
    n += hook_method("AMSDevice", "deviceGUID", YES, (IMP)hook_ams_device_guid, (IMP *)&orig_ams_device_guid);
    n += hook_method("AMSDevice", "uniqueDeviceId", YES, (IMP)hook_ams_unique_id, (IMP *)&orig_ams_unique_id);
    os_log(OS_LOG_DEFAULT, "NABU STORE16 installed=%{public}u revision=12 proc=%{public}s", n, getprogname());
}

/* Fast-fail NSPPrivateAccessTokenFetcher (ported from printlndarling/hakios-thyme inject_mescal.m)
 * to eliminate the 30s App Store launch timeout waiting for networkserviceproxy. */
static const char *pat_block_signature(id block) {
    struct {
        void *isa;
        int flags, reserved;
        void *invoke;
        struct {
            unsigned long reserved, size;
            void *rest[3];
        } *descriptor;
    } *b = (__bridge void *)block;
    if (!block || (b->flags & (1 << 30)) == 0 || !b->descriptor) return NULL;
    return (const char *)b->descriptor->rest[(b->flags & (1 << 25)) != 0 ? 2 : 0];
}

static void (*orig_pat_fetch)(id, SEL, dispatch_queue_t, id);
static void hook_pat_fetch(id self, SEL cmd, dispatch_queue_t queue, id handler) {
    const char *sig = pat_block_signature(handler);
    if (!sig || (strcmp(sig, "v24@?0@\"NSData\"8@\"NSError\"16") != 0 && strcmp(sig, "v24@?0@8@16") != 0)) {
        static atomic_bool s_pat_logged = false;
        if (!atomic_exchange(&s_pat_logged, true)) {
            os_log(OS_LOG_DEFAULT, "NABU STORE16 pat-passthrough sig=%{public}s proc=%{public}s", sig ? sig : "null", getprogname());
        }
        if (orig_pat_fetch) orig_pat_fetch(self, cmd, queue, handler);
        return;
    }
    static _Atomic uint32_t s_pat_cnt = 0;
    uint32_t c = atomic_fetch_add(&s_pat_cnt, 1u) + 1u;
    if (c <= 3u) {
        os_log(OS_LOG_DEFAULT, "NABU STORE16 pat-fastfail=1 proc=%{public}s", getprogname());
    }
    void (^done)(NSData *, NSError *) = [handler copy];
    NSError *err = [NSError errorWithDomain:@"NSPErrorDomain" code:1 userInfo:nil];
    dispatch_async(queue ? queue : dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        done(nil, err);
    });
}

static void try_install_pat(void) {
    static atomic_bool s_pat_hooked = false;
    if (atomic_load(&s_pat_hooked)) return;
    if (!objc_getClass("NSPPrivateAccessTokenFetcher")) return;
    if (atomic_exchange(&s_pat_hooked, true)) return;
    if (hook_method("NSPPrivateAccessTokenFetcher", "fetchTokenWithQueue:completionHandler:", NO, (IMP)hook_pat_fetch, (IMP *)&orig_pat_fetch)) {
        os_log(OS_LOG_DEFAULT, "NABU STORE16 pat-hooked=1 proc=%{public}s", getprogname());
    }
}

/* On 20F66 CFNetwork, set_preventsAppSSO: lives on NSURLSessionConfiguration (0x187ff1450),
 * not NSMutableURLRequest. Apply it on default/ephemeral configs outside accountsd. */
static void cfg_apply_no_appsso(id cfg) {
    if (!cfg) return;
    SEL sso = sel_registerName("set_preventsAppSSO:");
    if ([cfg respondsToSelector:sso]) {
        ((void(*)(id, SEL, BOOL))objc_msgSend)(cfg, sso, YES);
        static atomic_bool s_cfg_logged = false;
        if (!atomic_exchange(&s_cfg_logged, true)) {
            os_log(OS_LOG_DEFAULT, "NABU STORE16 cfg-no-appsso=1 proc=%{public}s", getprogname());
        }
    }
}

static id (*orig_cfg_default)(id, SEL);
static id hook_cfg_default(id self, SEL cmd) {
    id cfg = orig_cfg_default ? orig_cfg_default(self, cmd) : nil;
    cfg_apply_no_appsso(cfg);
    return cfg;
}

static id (*orig_cfg_ephemeral)(id, SEL);
static id hook_cfg_ephemeral(id self, SEL cmd) {
    id cfg = orig_cfg_ephemeral ? orig_cfg_ephemeral(self, cmd) : nil;
    cfg_apply_no_appsso(cfg);
    return cfg;
}

static void try_install_cfnetwork(void) {
    if (strcmp(getprogname(), "accountsd") == 0) return;
    static atomic_bool s_cfg_hooked = false;
    if (atomic_load(&s_cfg_hooked)) return;
    if (!objc_getClass("NSURLSessionConfiguration")) return;
    if (atomic_exchange(&s_cfg_hooked, true)) return;
    unsigned added = 0;
    added += hook_method("NSURLSessionConfiguration", "defaultSessionConfiguration", YES, (IMP)hook_cfg_default, (IMP *)&orig_cfg_default);
    added += hook_method("NSURLSessionConfiguration", "ephemeralSessionConfiguration", YES, (IMP)hook_cfg_ephemeral, (IMP *)&orig_cfg_ephemeral);
    if (added > 0) {
        os_log(OS_LOG_DEFAULT, "NABU STORE16 cfg-hooks=%{public}u proc=%{public}s", added, getprogname());
    }
}

/* Break the accountsd <-> akd deadlock in AMSVerifyCredentialsTask _retainIDMS:forAccount:
 * (0xb094) and ensure com.apple.account.iTunesStore exists in Accounts3.sqlite. */
static void (*orig_ams_retain_idms)(id, SEL, BOOL, id);
static void hook_ams_retain_idms(id self, SEL cmd, BOOL retain, id account) {
    if (!orig_ams_retain_idms) return;
    id keptSelf = self;
    id keptAcct = account;
    os_log(OS_LOG_DEFAULT, "NABU STORE16 async-retain-idms retain=%{public}d", retain ? 1 : 0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(500LL * NSEC_PER_MSEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            orig_ams_retain_idms(keptSelf, cmd, retain, keptAcct);
        }
    });
}

static id (*orig_acd_moc)(id, SEL);
static atomic_bool g_itunes_type_checked = false;

static id hook_acd_moc(id self, SEL cmd) {
    id context = orig_acd_moc ? orig_acd_moc(self, cmd) : nil;
    if (context && !atomic_exchange(&g_itunes_type_checked, true)) {
        id conn = self;
        id ctx = context;
        SEL performSel = sel_registerName("performBlock:");
        if ([ctx respondsToSelector:performSel]) {
            void (^work)(void) = ^{
                @autoreleasepool {
                    Class frCls = objc_getClass("NSFetchRequest");
                    Class predCls = objc_getClass("NSPredicate");
                    Class initCls = objc_getClass("ACDDatabaseInitializer");
                    if (!frCls || !predCls || !initCls) {
                        os_log(OS_LOG_DEFAULT, "NABU STORE16 accountsd-itunes-type missing-cls=1");
                        return;
                    }
                    id fr = ((id(*)(id, SEL, id))objc_msgSend)((id)frCls, sel_registerName("fetchRequestWithEntityName:"), @"AccountType");
                    id pred = ((id(*)(id, SEL, id, id))objc_msgSend)((id)predCls, sel_registerName("predicateWithFormat:argumentArray:"),
                                                                     @"identifier == %@", @[@"com.apple.account.iTunesStore"]);
                    ((void(*)(id, SEL, id))objc_msgSend)(fr, sel_registerName("setPredicate:"), pred);
                    NSError *ferr = nil;
                    NSUInteger count = ((NSUInteger(*)(id, SEL, id, NSError *__autoreleasing *))objc_msgSend)(
                        ctx, sel_registerName("countForFetchRequest:error:"), fr, &ferr);
                    if (count != NSNotFound && count > 0) {
                        os_log(OS_LOG_DEFAULT, "NABU STORE16 accountsd-itunes-type seeded=0 present=1");
                        return;
                    }
                    typedef id (*init_conn_fn_t)(__attribute__((ns_consumed)) id, SEL, id) __attribute__((ns_returns_retained));
                    id rawInit = ((store_alloc_fn_t)objc_msgSend)((id)initCls, sel_registerName("alloc"));
                    id initializer = rawInit ? ((init_conn_fn_t)objc_msgSend)(rawInit, sel_registerName("initWithDatabaseConnection:"), conn) : nil;
                    SEL addSel = sel_registerName("_addiTunesStoreAccountType");
                    if (!initializer || ![initializer respondsToSelector:addSel]) {
                        os_log(OS_LOG_DEFAULT, "NABU STORE16 accountsd-itunes-type seeded=0 missing-sel=1");
                        return;
                    }
                    ((void(*)(id, SEL))objc_msgSend)(initializer, addSel);
                    NSError *serr = nil;
                    BOOL ok = ((BOOL(*)(id, SEL, NSError *__autoreleasing *))objc_msgSend)(
                        conn, sel_registerName("saveWithError:"), &serr);
                    os_log(OS_LOG_DEFAULT, "NABU STORE16 accountsd-itunes-type seeded=1 ok=%{public}d err=%{public}ld",
                           ok ? 1 : 0, (long)serr.code);
                }
            };
            ((void(*)(id, SEL, void(^)(void)))objc_msgSend)(ctx, performSel, work);
        }
    }
    return context;
}

static void try_install_accountsd_hooks(void) {
    if (strcmp(getprogname(), "accountsd") != 0) return;
    static int h_retain, h_moc;
    if (!h_retain && hook_method("AMSVerifyCredentialsTask", "_retainIDMS:forAccount:", NO, (IMP)hook_ams_retain_idms, (IMP *)&orig_ams_retain_idms)) {
        h_retain = 1;
        os_log(OS_LOG_DEFAULT, "NABU STORE16 accountsd-retain-hook=1");
    }
    if (!h_moc && hook_method("ACDDatabaseConnection", "managedObjectContext", NO, (IMP)hook_acd_moc, (IMP *)&orig_acd_moc)) {
        h_moc = 1;
        os_log(OS_LOG_DEFAULT, "NABU STORE16 accountsd-moc-hook=1");
    }
}

static void try_install_ss_device(void) {
    static int h_ss_dt, h_ss_uid, h_ssv_sig, h_ssv_isig, h_ssv_comp, h_ssv_primed;
    static int h_ssv_sub1, h_ssv_sub2, h_ssv_sub3, h_ssv_sub4, h_ssv_sub5, h_ssv_sub6, h_ssv_ctx;
    unsigned added = 0;
    if (!h_ss_dt && hook_method("SSDevice", "_fairPlayDeviceTypeString", NO, (IMP)hook_dt1_string, NULL)) { h_ss_dt = 1; added++; }
    if (!h_ss_uid && hook_method("SSDevice", "uniqueDeviceIdentifier", NO, (IMP)hook_ss_unique_id, (IMP *)&orig_ss_unique_id)) { h_ss_uid = 1; added++; }
    if (!h_ssv_sig && hook_method("SSVFairPlaySAPSession", "signatureWithData:error:", NO, (IMP)hook_ssv_sig_err, (IMP *)&orig_ssv_sig_err)) { h_ssv_sig = 1; added++; }
    if (!h_ssv_isig && hook_method("SSVFairPlaySAPSession", "_signData:error:", NO, (IMP)hook_ssv_isig_err, (IMP *)&orig_ssv_isig_err)) { h_ssv_isig = 1; added++; }
    if (!h_ssv_comp && hook_method("SSVFairPlaySAPSession", "signData:completionBlock:", NO, (IMP)hook_ssv_sign_comp, (IMP *)&orig_ssv_sign_comp)) { h_ssv_comp = 1; added++; }
    if (!h_ssv_primed && hook_method("SSVFairPlaySAPSession", "primed", NO, (IMP)hook_ssv_primed, NULL)) { h_ssv_primed = 1; added++; }
    if (!h_ssv_sub1 && hook_method("SSVFairPlaySubscriptionController", "_enumerateSubscriptionInfoUsingBlock:", NO, (IMP)hook_ssv_sub_enum, NULL)) { h_ssv_sub1 = 1; added++; }
    if (!h_ssv_sub2 && hook_method("SSVFairPlaySubscriptionController", "subscriptionStatusForAccountUniqueIdentifier:", NO, (IMP)hook_ssv_sub_status, NULL)) { h_ssv_sub2 = 1; added++; }
    if (!h_ssv_sub3 && hook_method("SSVFairPlaySubscriptionController", "stopSubscriptionLease:", NO, (IMP)hook_ssv_sub_fail1, NULL)) { h_ssv_sub3 = 1; added++; }
    if (!h_ssv_sub4 && hook_method("SSVFairPlaySubscriptionController", "importSubscriptionKeyBagData:returningError:", NO, (IMP)hook_ssv_sub_fail2, NULL)) { h_ssv_sub4 = 1; added++; }
    if (!h_ssv_sub5 && hook_method("SSVFairPlaySubscriptionController", "importSubscriptionKeyBagData:leaseInfoData:returningError:", NO, (IMP)hook_ssv_sub_fail3, NULL)) { h_ssv_sub5 = 1; added++; }
    if (!h_ssv_sub6 && hook_method("SSVFairPlaySubscriptionController", "generateSubscriptionBagRequestWithAccountUniqueIdentifier:transactionType:machineIDData:returningSubscriptionBagData:error:", NO, (IMP)hook_ssv_sub_gen_bag, NULL)) { h_ssv_sub6 = 1; added++; }
    if (!h_ssv_ctx && hook_method("SSVFairPlaySAPContext", "initWithSAPVersion:", NO, (IMP)hook_ssv_sap_ctx_init, NULL)) { h_ssv_ctx = 1; added++; }
    if (added > 0) {
        os_log(OS_LOG_DEFAULT, "NABU STORE16 ss-device hooks=%{public}u proc=%{public}s", added, getprogname());
    }
}

static void on_image_added(const struct mach_header *hdr, intptr_t slide) {
    (void)hdr; (void)slide;
    try_install_ams();
    try_install_ss_device();
    try_install_pat();
    try_install_cfnetwork();
    try_install_accountsd_hooks();
}

static int wants_store_hooks(const char *p) {
    return p && (!strcmp(p, "AppStore") || !strcmp(p, "appstored") || !strcmp(p, "amsaccountsd") ||
                 !strcmp(p, "amsengagementd") || !strcmp(p, "storekitd") || !strcmp(p, "itunesstored") ||
                 !strcmp(p, "accountsd") || !strcmp(p, "jetpackassetd") || !strcmp(p, "appstorecomponentsd"));
}

__attribute__((constructor)) static void initialize(void) {
    if (!wants_store_hooks(getprogname())) return;
    _dyld_register_func_for_add_image(on_image_added);
    try_install_ams();
    try_install_ss_device();
    try_install_pat();
    try_install_cfnetwork();
    try_install_accountsd_hooks();
}
