// libdarwin-downloads.mm: Fix Safari download save stall (com.apple.DocumentManagerCore.Downloads
// SIGSEGV in DesktopServicesPriv + 0x2e4e4) by implementing DLDocumentDownloads directly via NSFileManager
// into On My iPhone -> Downloads (group.com.apple.FileProvider.LocalStorage/File Provider Storage/Downloads).
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <fcntl.h>
#import <stdarg.h>
#import <stdio.h>
#import <string.h>
#import <unistd.h>

static void
dl_log(const char *fmt, ...)
{
	char buf[512];
	va_list ap;
	va_start(ap, fmt);
	int n = vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	if (n <= 0) return;
	if (n > (int)sizeof(buf) - 1) n = (int)sizeof(buf) - 1;
	int fd = open("/dev/console", O_WRONLY | O_APPEND | O_NOCTTY | O_NONBLOCK | O_CLOEXEC);
	if (fd >= 0) {
		(void)write(fd, buf, (size_t)n);
		close(fd);
	}
}

static NSURL *
dl_downloads_dir(void)
{
	NSFileManager *fm = [NSFileManager defaultManager];
	NSURL *base = [fm containerURLForSecurityApplicationGroupIdentifier:@"group.com.apple.FileProvider.LocalStorage"];
	if (base == nil) {
		// Fallback: scan /private/var/mobile/Containers/Shared/AppGroup
		NSString *root = @"/private/var/mobile/Containers/Shared/AppGroup";
		NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:root error:nil];
		for (NSString *uuid in items) {
			NSString *meta = [[root stringByAppendingPathComponent:uuid]
			    stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"];
			NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:meta];
			if ([d[@"MCMMetadataIdentifier"] isEqualToString:@"group.com.apple.FileProvider.LocalStorage"]) {
				base = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:uuid] isDirectory:YES];
				break;
			}
		}
	}
	NSURL *dlDir = nil;
	if (base != nil) {
		dlDir = [[base URLByAppendingPathComponent:@"File Provider Storage" isDirectory:YES]
		    URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
	} else {
		dlDir = [NSURL fileURLWithPath:@"/private/var/mobile/Media/Downloads" isDirectory:YES];
	}
	[fm createDirectoryAtURL:dlDir withIntermediateDirectories:YES attributes:nil error:nil];
	return dlDir;
}

static NSURL *
dl_extract_url(id obj)
{
	if (obj == nil) return nil;
	if ([obj isKindOfClass:[NSURL class]]) return (NSURL *)obj;
	SEL s = sel_registerName("url");
	if ([obj respondsToSelector:s]) {
		id u = ((id (*)(id, SEL))objc_msgSend)(obj, s);
		if ([u isKindOfClass:[NSURL class]]) return (NSURL *)u;
	}
	return nil;
}

static id
dl_wrap_url(NSURL *url, NSError **errOut)
{
	if (url == nil) return nil;
	Class cls = objc_getClass("FPSandboxingURLWrapper");
	if (cls != Nil) {
		SEL s = sel_registerName("wrapperWithURL:readonly:error:");
		if ([cls respondsToSelector:s]) {
			id w = ((id (*)(id, SEL, id, BOOL, NSError *__autoreleasing *))objc_msgSend)(
			    (id)cls, s, url, NO, errOut);
			if (w != nil) return w;
		}
	}
	return url;
}

static NSURL *
dl_unique_dst(NSURL *dir, NSString *filename)
{
	if (filename == nil || filename.length == 0) filename = @"download";
	NSFileManager *fm = [NSFileManager defaultManager];
	NSURL *cand = [dir URLByAppendingPathComponent:filename];
	if (![fm fileExistsAtPath:cand.path]) return cand;
	NSString *stem = [filename stringByDeletingPathExtension];
	NSString *ext = [filename pathExtension];
	for (int i = 2; i < 1000; i++) {
		NSString *name = ext.length > 0
		    ? [NSString stringWithFormat:@"%@ (%d).%@", stem, i, ext]
		    : [NSString stringWithFormat:@"%@ (%d)", stem, i];
		cand = [dir URLByAppendingPathComponent:name];
		if (![fm fileExistsAtPath:cand.path]) return cand;
	}
	return cand;
}

static BOOL
dl_move_or_copy(NSURL *src, NSURL *dst, NSError **errOut)
{
	NSFileManager *fm = [NSFileManager defaultManager];
	NSError *err = nil;
	if ([fm moveItemAtURL:src toURL:dst error:&err]) {
		return YES;
	}
	err = nil;
	if ([fm copyItemAtURL:src toURL:dst error:&err]) {
		[fm removeItemAtURL:src error:nil];
		return YES;
	}
	if (errOut != NULL) *errOut = err;
	return NO;
}

static void
dl_do_import(id srcObj, void (^handler)(id, NSError *))
{
	if (handler == nil) return;
	NSURL *srcURL = dl_extract_url(srcObj);
	if (srcURL == nil) {
		NSError *e = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileNoSuchFileError userInfo:nil];
		handler(nil, e);
		return;
	}
	BOOL scoped = [srcURL startAccessingSecurityScopedResource];
	NSURL *dir = dl_downloads_dir();
	NSURL *dstURL = dl_unique_dst(dir, srcURL.lastPathComponent);
	NSError *err = nil;
	BOOL ok = dl_move_or_copy(srcURL, dstURL, &err);
	if (scoped) [srcURL stopAccessingSecurityScopedResource];
	if (!ok) {
		dl_log("hakios-downloads: import FAIL %s -> %s err=%s\n",
		    srcURL.path.UTF8String ?: "-", dstURL.path.UTF8String ?: "-",
		    err.localizedDescription.UTF8String ?: "-");
		handler(nil, err);
		return;
	}
	NSError *werr = nil;
	id wrapped = dl_wrap_url(dstURL, &werr);
	dl_log("hakios-downloads: imported %s\n", dstURL.lastPathComponent.UTF8String ?: "-");
	handler(wrapped, werr);
}

static void
hook_import_placeholder(id self, SEL _cmd, id srcWrapper, id handler)
{
	(void)self; (void)_cmd;
	dl_do_import(srcWrapper, (void (^)(id, NSError *))handler);
}

static void
hook_import_to_loc(id self, SEL _cmd, id srcWrapper, NSInteger loc, id handler)
{
	(void)self; (void)_cmd; (void)loc;
	dl_do_import(srcWrapper, (void (^)(id, NSError *))handler);
}

static void
hook_import_to_docs(id self, SEL _cmd, id srcWrapper, id handler)
{
	(void)self; (void)_cmd;
	dl_do_import(srcWrapper, (void (^)(id, NSError *))handler);
}

static void
hook_replace_placeholder(id self, SEL _cmd, id phWrapper, id finalWrapper, id handler)
{
	(void)self; (void)_cmd;
	void (^cb)(id, NSError *) = (void (^)(id, NSError *))handler;
	if (cb == nil) return;
	NSURL *phURL = dl_extract_url(phWrapper);
	NSURL *finalURL = dl_extract_url(finalWrapper);
	if (phURL == nil || finalURL == nil) {
		NSError *e = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileNoSuchFileError userInfo:nil];
		cb(nil, e);
		return;
	}
	BOOL s1 = [phURL startAccessingSecurityScopedResource];
	BOOL s2 = [finalURL startAccessingSecurityScopedResource];
	NSFileManager *fm = [NSFileManager defaultManager];
	// Target final filename in same directory as placeholder (strip .download if present)
	NSURL *dir = [phURL URLByDeletingLastPathComponent] ?: dl_downloads_dir();
	NSString *finalName = finalURL.lastPathComponent;
	if (finalName.length == 0 || [finalName hasSuffix:@".download"]) {
		finalName = [phURL.lastPathComponent stringByReplacingOccurrencesOfString:@".download" withString:@""];
	}
	NSURL *dstURL = [dir URLByAppendingPathComponent:finalName];
	if (![dstURL.path isEqualToString:phURL.path] && [fm fileExistsAtPath:dstURL.path]) {
		dstURL = dl_unique_dst(dir, finalName);
	}
	[fm removeItemAtURL:phURL error:nil];
	NSError *err = nil;
	BOOL ok = dl_move_or_copy(finalURL, dstURL, &err);
	if (s1) [phURL stopAccessingSecurityScopedResource];
	if (s2) [finalURL stopAccessingSecurityScopedResource];
	if (!ok) {
		dl_log("hakios-downloads: replace FAIL %s -> %s err=%s\n",
		    finalURL.path.UTF8String ?: "-", dstURL.path.UTF8String ?: "-",
		    err.localizedDescription.UTF8String ?: "-");
		cb(nil, err);
		return;
	}
	NSError *werr = nil;
	id wrapped = dl_wrap_url(dstURL, &werr);
	dl_log("hakios-downloads: saved %s\n", dstURL.lastPathComponent.UTF8String ?: "-");
	cb(wrapped, werr);
}

static void
hook_named_loc_exists(id self, SEL _cmd, NSInteger loc, id handler)
{
	(void)self; (void)_cmd; (void)loc;
	void (^cb)(BOOL, NSError *) = (void (^)(BOOL, NSError *))handler;
	(void)dl_downloads_dir();
	if (cb != nil) cb(YES, nil);
}

static void
hook_method(Class cls, const char *selName, IMP imp)
{
	SEL sel = sel_registerName(selName);
	Method m = class_getInstanceMethod(cls, sel);
	if (m != NULL) {
		method_setImplementation(m, imp);
	}
}

__attribute__((constructor))
static void
hakios_downloads_init(void)
{
	Class cls = objc_getClass("DLDocumentDownloads");
	if (cls == Nil) return;
	hook_method(cls, "importPlaceholderAtURLToDownloadsDirectory:completionHandler:", (IMP)hook_import_placeholder);
	hook_method(cls, "importItemAtURL:toLocation:completionHandler:", (IMP)hook_import_to_loc);
	hook_method(cls, "importItemAtURLToDocuments:completionHandler:", (IMP)hook_import_to_docs);
	hook_method(cls, "replacePlaceholder:withFinalFileURL:completionHandler:", (IMP)hook_replace_placeholder);
	hook_method(cls, "namedLocationExists:completionHandler:", (IMP)hook_named_loc_exists);
	dl_log("hakios-downloads: hooked DLDocumentDownloads (bypass DesktopServicesPriv crash)\n");
}
