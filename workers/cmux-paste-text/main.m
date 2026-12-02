#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <dispatch/dispatch.h>
#import <errno.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <unistd.h>
#import <arpa/inet.h>

static NSString * const kWorkerMode = @"--cmux-plain-text-paste-worker";
static NSString * const kServerMode = @"--cmux-plain-text-paste-server";
static NSString * const kWorkingDirectoryArgument = @"--cmux-paste-preparation-working-directory";
static NSString * const kWorkingDirectoryPrefix = @"cmux-paste-preparation-";
static NSString * const kRequestFilename = @"request.json";
static NSString * const kResponseFilename = @"response.json";
static NSString * const kPayloadFilename = @"text-payload.txt";
static NSString * const kUTF8PlainTextType = @"public.utf8-plain-text";
static const NSUInteger kMaximumTextByteCount = 16 * 1024 * 1024;
static const NSUInteger kMaximumImageByteCount = 10 * 1024 * 1024;
static const int kImagePayloadStatus = 1;
static const int kOversizedImageStatus = 2;
static const int kIneligibleStatus = 73;
// Retained for this one-shot process. The parent owns reaping; neither source
// closes stdin before process exit. Supervision must run while a provider blocks.
static dispatch_source_t gParentSource;
static dispatch_source_t gDeadlineSource;

static NSString *workingDirectoryPath(NSArray<NSString *> *arguments) {
    NSUInteger index = [arguments indexOfObject:kWorkingDirectoryArgument];
    if (index == NSNotFound || index + 1 >= arguments.count) {
        return nil;
    }
    return [arguments[index + 1] stringByStandardizingPath];
}

static BOOL isSafeWorkingDirectory(NSString *path) {
    NSString *temporaryDirectory = [NSTemporaryDirectory() stringByStandardizingPath];
    NSString *parent = [path stringByDeletingLastPathComponent];
    NSString *name = [path lastPathComponent];
    if (![path hasPrefix:@"/"] || ![parent isEqualToString:temporaryDirectory] ||
        ![name hasPrefix:kWorkingDirectoryPrefix]) {
        return NO;
    }

    NSString *identifier = [name substringFromIndex:kWorkingDirectoryPrefix.length];
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:identifier];
    BOOL isDirectory = NO;
    BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDirectory];
    struct stat metadata = {0};
    BOOL isSymlink = lstat(path.fileSystemRepresentation, &metadata) == 0 && S_ISLNK(metadata.st_mode);
    return uuid != nil && exists && isDirectory && !isSymlink &&
        metadata.st_uid == getuid() && (metadata.st_mode & 0777) == 0700;
}

static void terminateWorker(NSString *workingDirectory, int status) {
    [[NSFileManager defaultManager] removeItemAtPath:workingDirectory error:nil];
    _exit(status);
}

static void installSupervisor(NSString *workingDirectory) {
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    gParentSource = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_READ,
        STDIN_FILENO,
        0,
        queue
    );
    if (gParentSource == nil) {
        terminateWorker(workingDirectory, 71);
    }
    dispatch_source_set_event_handler(gParentSource, ^{
        char byte = 0;
        ssize_t count = read(STDIN_FILENO, &byte, sizeof(byte));
        if (count == 0 || (count < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) {
            terminateWorker(workingDirectory, 125);
        }
    });
    dispatch_resume(gParentSource);

    gDeadlineSource = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_TIMER,
        0,
        0,
        queue
    );
    if (gDeadlineSource == nil) {
        terminateWorker(workingDirectory, 71);
    }
    dispatch_source_set_timer(
        gDeadlineSource,
        dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC),
        DISPATCH_TIME_FOREVER,
        100 * NSEC_PER_MSEC
    );
    dispatch_source_set_event_handler(gDeadlineSource, ^{
        terminateWorker(workingDirectory, 124);
    });
    dispatch_resume(gDeadlineSource);
}

static BOOL isImageType(NSString *typeIdentifier) {
    if ([typeIdentifier isEqualToString:NSPasteboardTypeTIFF] ||
        [typeIdentifier isEqualToString:NSPasteboardTypePNG]) {
        return YES;
    }
    UTType *type = [UTType typeWithIdentifier:typeIdentifier];
    return type != nil && [type conformsToType:UTTypeImage];
}

static BOOL isPlainTextType(NSString *typeIdentifier) {
    if ([typeIdentifier isEqualToString:NSPasteboardTypeString] ||
        [typeIdentifier isEqualToString:kUTF8PlainTextType]) {
        return YES;
    }
    if ([typeIdentifier isEqualToString:NSPasteboardTypeHTML] ||
        [typeIdentifier isEqualToString:NSPasteboardTypeRTF] ||
        [typeIdentifier isEqualToString:NSPasteboardTypeRTFD] ||
        [typeIdentifier isEqualToString:NSPasteboardTypeFileURL] ||
        [typeIdentifier isEqualToString:NSPasteboardTypeURL] ||
        isImageType(typeIdentifier)) {
        return NO;
    }
    UTType *type = [UTType typeWithIdentifier:typeIdentifier];
    return type != nil && [type conformsToType:UTTypePlainText];
}

static BOOL isFileOrPromisedURLType(NSString *typeIdentifier) {
    return [typeIdentifier isEqualToString:NSPasteboardTypeFileURL] ||
        [typeIdentifier isEqualToString:@"NSFilenamesPboardType"] ||
        [typeIdentifier isEqualToString:@"com.apple.pasteboard.promised-file-url"];
}

static BOOL isTIFFTypeIdentifier(NSString *typeIdentifier) {
    if ([typeIdentifier isEqualToString:NSPasteboardTypeTIFF]) {
        return YES;
    }
    UTType *type = [UTType typeWithIdentifier:typeIdentifier];
    return type != nil && [type conformsToType:UTTypeTIFF];
}

// Single-pass ImageIO TIFF -> PNG conversion avoids AppKit's double/triple
// NSImage -> tiffRepresentation -> NSBitmapImageRep transcode path.
static NSData *transcodeToPNG(NSData *rawData) {
    if (rawData.length == 0) {
        return nil;
    }
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)rawData, NULL);
    if (source == NULL) {
        return nil;
    }
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    if (image == NULL) {
        return nil;
    }
    NSMutableData *pngData = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)pngData,
        (__bridge CFStringRef)UTTypePNG.identifier,
        1,
        NULL
    );
    if (destination == NULL) {
        CGImageRelease(image);
        return nil;
    }
    CGImageDestinationAddImage(destination, image, NULL);
    BOOL ok = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    CGImageRelease(image);
    return (ok && pngData.length > 0) ? pngData : nil;
}

static int prepareDirectImage(
    NSPasteboard *pasteboard,
    NSArray<NSPasteboardType> *types,
    NSInteger expectedChangeCount,
    NSData * __autoreleasing *payloadOut
) {
    NSData *imageBytes = nil;
    NSString *fileExtension = nil;

    if ([types containsObject:NSPasteboardTypePNG]) {
        NSData *png = [pasteboard dataForType:NSPasteboardTypePNG];
        if (png.length > 0) {
            imageBytes = png;
            fileExtension = @"png";
        }
    }

    if (imageBytes == nil) {
        NSPasteboardType tiffCandidate = nil;
        for (NSPasteboardType type in types) {
            if ([type isEqualToString:NSPasteboardTypePNG] || !isImageType(type)) {
                continue;
            }
            if (isTIFFTypeIdentifier(type)) {
                if (tiffCandidate == nil) {
                    tiffCandidate = type;
                }
                continue;
            }
            UTType *utType = [UTType typeWithIdentifier:type];
            NSString *ext = utType.preferredFilenameExtension;
            if (ext.length == 0) {
                continue;
            }
            NSData *raw = [pasteboard dataForType:type];
            if (raw.length > 0) {
                imageBytes = raw;
                fileExtension = ext.lowercaseString;
                break;
            }
        }
        if (imageBytes == nil && tiffCandidate != nil) {
            NSData *rawTiff = [pasteboard dataForType:tiffCandidate];
            if (rawTiff.length > 0) {
                NSData *png = transcodeToPNG(rawTiff);
                if (png.length > 0) {
                    imageBytes = png;
                    fileExtension = @"png";
                }
            }
        }
    }

    if (pasteboard.changeCount != expectedChangeCount) {
        return 0;
    }
    if (imageBytes == nil || fileExtension.length == 0) {
        return kIneligibleStatus;
    }
    if (imageBytes.length > kMaximumImageByteCount) {
        return kOversizedImageStatus;
    }
    NSData *extData = [fileExtension dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    if (extData == nil || extData.length == 0 || extData.length > 16) {
        return kIneligibleStatus;
    }
    NSMutableData *framed = [NSMutableData dataWithCapacity:extData.length + 1 + imageBytes.length];
    [framed appendData:extData];
    uint8_t zero = 0;
    [framed appendBytes:&zero length:1];
    [framed appendData:imageBytes];
    *payloadOut = framed;
    return kImagePayloadStatus;
}

// Fast ASCII check on rich-text companion bytes: if HTML/RTF contains no
// non-ASCII bytes, HTML numeric entities (&#), or RTF unicode escapes (\u),
// PasteboardTextFidelity can never prefer rich text over plain text (e.g.
// code snippets containing Swift/JS `??` operators copied from an IDE/browser).
static BOOL richTextMayContainNonASCII(NSPasteboard *pasteboard, NSArray<NSPasteboardType> *types) {
    NSArray<NSPasteboardType> *richTypes = @[NSPasteboardTypeHTML, NSPasteboardTypeRTF];
    for (NSPasteboardType type in richTypes) {
        if (![types containsObject:type]) {
            continue;
        }
        NSData *data = [pasteboard dataForType:type];
        if (data.length == 0) {
            continue;
        }
        if (data.length > 512 * 1024) {
            return YES;
        }
        const uint8_t *bytes = (const uint8_t *)data.bytes;
        BOOL isHTML = [type isEqualToString:NSPasteboardTypeHTML];
        for (NSUInteger i = 0; i < data.length; i++) {
            uint8_t b = bytes[i];
            if (b >= 0x80) {
                return YES;
            }
            if (isHTML && b == '&' && i + 1 < data.length && bytes[i + 1] == '#') {
                return YES;
            }
            if (!isHTML && b == '\\' && i + 1 < data.length && (bytes[i + 1] == 'u' || bytes[i + 1] == '\'')) {
                return YES;
            }
        }
    }
    return NO;
}

// Emit the same Codable envelope as TerminalPastePreparationWorker. Both
// workers use the existing validator, byte cap and file-ownership boundary.
static void writeResponse(NSString *workingDirectory, BOOL hasText) {
    NSDictionary *response = hasText ? @{
        @"textPayload": @{
            @"destination": @{ @"terminal": @{} },
            @"filename": kPayloadFilename
        },
        @"ownedTemporaryImageNames": @[]
    } : @{
        @"result": @{ @"terminal": @{ @"_0": @{ @"reject": @{} } } },
        @"ownedTemporaryImageNames": @[]
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:response options:0 error:nil];
    if (data == nil) {
        terminateWorker(workingDirectory, 74);
    }
    NSString *path = [workingDirectory stringByAppendingPathComponent:kResponseFilename];
    if (![data writeToFile:path options:NSDataWritingAtomic error:nil] || chmod(path.fileSystemRepresentation, 0600) != 0) {
        terminateWorker(workingDirectory, 74);
    }
}

static int preparePlainText(NSDictionary *request, BOOL allowServerFastPaths, NSData * __autoreleasing *payloadOut) {
    NSDictionary *pasteboardRequest = [request isKindOfClass:NSDictionary.class] ? request[@"pasteboard"] : nil;
    NSString *pasteboardName = [pasteboardRequest isKindOfClass:NSDictionary.class] ? pasteboardRequest[@"pasteboardName"] : nil;
    NSNumber *expectedChangeCount = [pasteboardRequest isKindOfClass:NSDictionary.class] ? pasteboardRequest[@"changeCount"] : nil;
    if (![pasteboardName isKindOfClass:NSString.class] || ![expectedChangeCount isKindOfClass:NSNumber.class]) {
        return 65;
    }

    NSDictionary *mode = [request[@"mode"] isKindOfClass:NSDictionary.class]
        ? request[@"mode"] : nil;
    BOOL isNativePaste = mode[@"paste"] != nil;
    BOOL isPlainTextRead = mode[@"plainText"] != nil;
    if (mode == nil || (!isNativePaste && !isPlainTextRead) ||
        ![request[@"destination"] isKindOfClass:NSDictionary.class] ||
        request[@"destination"][@"terminal"] == nil ||
        request[@"snapshotMaximumByteCount"] != nil) {
        return kIneligibleStatus;
    }

    NSPasteboard *pasteboard = [NSPasteboard pasteboardWithName:pasteboardName];
    if (pasteboard == nil || pasteboard.changeCount != expectedChangeCount.integerValue) {
        return 0;
    }

    NSArray<NSPasteboardType> *types = pasteboard.types ?: @[];
    BOOL hasPlainText = NO;
    BOOL hasImage = NO;
    BOOL hasWebURL = NO;
    BOOL hasRTFD = [types containsObject:NSPasteboardTypeRTFD];
    BOOL hasRichText = [types containsObject:NSPasteboardTypeHTML] ||
        [types containsObject:NSPasteboardTypeRTF] ||
        hasRTFD;
    for (NSPasteboardType type in types) {
        if (isNativePaste && isFileOrPromisedURLType(type)) {
            return kIneligibleStatus;
        }
        if ([type isEqualToString:NSPasteboardTypeURL]) {
            hasWebURL = YES;
        }
        if (isImageType(type)) {
            hasImage = YES;
        }
        hasPlainText = hasPlainText || isPlainTextType(type);
    }

    // Direct clipboard image paste (screenshots, Copy Image) in server mode:
    // materialize image bytes inside this warm helper without re-execing the
    // 24 MB cmux binary. Mixed image+text/HTML stays on the full worker so
    // HTML-vs-image fidelity rules remain exact.
    if (isNativePaste && hasImage) {
        if (allowServerFastPaths && !hasPlainText && !hasRichText && !hasRTFD) {
            return prepareDirectImage(pasteboard, types, expectedChangeCount.integerValue, payloadOut);
        }
        return kIneligibleStatus;
    }

    // Match TerminalPasteboardService.stringContents for non-file web URLs
    // without spawning the full app binary.
    if (isNativePaste && hasWebURL && !hasRTFD) {
        if (!allowServerFastPaths) {
            return kIneligibleStatus;
        }
        NSArray *objects = [pasteboard readObjectsForClasses:@[NSURL.class] options:nil];
        if (pasteboard.changeCount != expectedChangeCount.integerValue) {
            return 0;
        }
        if (objects.count > 0) {
            NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:objects.count];
            for (id obj in objects) {
                if (![obj isKindOfClass:NSURL.class]) {
                    return kIneligibleStatus;
                }
                NSURL *url = (NSURL *)obj;
                if (url.isFileURL || url.absoluteString.length == 0) {
                    return kIneligibleStatus;
                }
                [parts addObject:url.absoluteString];
            }
            NSString *joined = [parts componentsJoinedByString:@" "];
            NSData *payload = [joined dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
            if (payload == nil || payload.length > kMaximumTextByteCount) {
                return 74;
            }
            *payloadOut = payload;
            return 0;
        }
    }

    if (!hasPlainText) {
        return isPlainTextRead ? 0 : kIneligibleStatus;
    }

    NSMutableArray<NSPasteboardType> *preferredTypes = [NSMutableArray arrayWithObject:kUTF8PlainTextType];
    if (![preferredTypes containsObject:NSPasteboardTypeString]) {
        [preferredTypes addObject:NSPasteboardTypeString];
    }
    [preferredTypes addObjectsFromArray:types];
    NSString *text = nil;
    for (NSPasteboardType type in preferredTypes) {
        if (![types containsObject:type] || !isPlainTextType(type)) {
            continue;
        }
        NSString *candidate = [pasteboard stringForType:type];
        if (candidate.length > 0) {
            text = candidate;
            break;
        }
    }
    if (pasteboard.changeCount != expectedChangeCount.integerValue) {
        return 0;
    }
    if (text == nil) {
        if (isNativePaste && hasRichText) {
            return kIneligibleStatus;
        }
        return 0;
    }

    // Match PasteboardTextFidelity.shouldInspectRichTextForPlainTextLoss:
    // U+FFFD always escalates to the full worker; a run of "??" only escalates
    // when the rich-text companion can actually supply non-ASCII characters
    // (avoiding a 24 MB binary re-exec on Swift/JS `??` code snippets).
    if (isNativePaste && hasRichText) {
        BOOL hasReplacementChar = NO;
        BOOL hasDoubleQuestion = NO;
        unichar previous = 0;
        for (NSUInteger index = 0; index < text.length; index++) {
            unichar character = [text characterAtIndex:index];
            if (character == 0xFFFD) {
                hasReplacementChar = YES;
                break;
            }
            if (character == '?' && previous == '?') {
                hasDoubleQuestion = YES;
            }
            previous = character;
        }
        if (hasReplacementChar || (hasDoubleQuestion && (hasRTFD || richTextMayContainNonASCII(pasteboard, types)))) {
            return kIneligibleStatus;
        }
    }

    NSData *payload = [text dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    if (payload == nil || payload.length > kMaximumTextByteCount) {
        return 74;
    }
    *payloadOut = payload;
    return 0;
}

static int runWorker(NSArray<NSString *> *arguments) {
    NSString *workingDirectory = workingDirectoryPath(arguments);
    if (workingDirectory == nil || !isSafeWorkingDirectory(workingDirectory)) {
        return 64;
    }
    installSupervisor(workingDirectory);

    NSString *requestPath = [workingDirectory stringByAppendingPathComponent:kRequestFilename];
    NSData *requestData = [NSData dataWithContentsOfFile:requestPath options:NSDataReadingMappedIfSafe error:nil];
    NSDictionary *request = requestData == nil ? nil : [NSJSONSerialization JSONObjectWithData:requestData options:0 error:nil];
    NSData *payload = nil;
    int status = preparePlainText(request, NO, &payload);
    if (status != 0) {
        return status;
    }
    if (payload != nil) {
        NSString *payloadPath = [workingDirectory stringByAppendingPathComponent:kPayloadFilename];
        if (![payload writeToFile:payloadPath options:NSDataWritingAtomic error:nil] || chmod(payloadPath.fileSystemRepresentation, 0600) != 0) {
            return 74;
        }
    }
    writeResponse(workingDirectory, payload != nil);
    return 0;
}

static void armServerDeadline(BOOL active) {
    dispatch_source_set_timer(gDeadlineSource,
        active ? dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC) : DISPATCH_TIME_FOREVER,
        DISPATCH_TIME_FOREVER, 100 * NSEC_PER_MSEC);
}

// The server reads one bounded metadata request at a time. It never observes
// clipboard payloads while idle and has no temporary-file transport to delay
// capture of a dictation sender's short-lived clipboard generation.
static int runServer(void) {
    pid_t parent = getppid();
    if (parent == 1) {
        return 125;
    }
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    // stdin carries requests, so observe parent exit independently of a provider
    // that may block the thread reading them. The app kills cancelled requests.
    gParentSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)parent, DISPATCH_PROC_EXIT, queue);
    gDeadlineSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    if (gParentSource == nil || gDeadlineSource == nil) {
        return 71;
    }
    dispatch_source_set_event_handler(gParentSource, ^{ _exit(125); });
    dispatch_source_set_event_handler(gDeadlineSource, ^{ _exit(124); });
    armServerDeadline(YES);
    dispatch_resume(gParentSource);
    dispatch_resume(gDeadlineSource);
    if (getppid() != parent) {
        return 125;
    }
    // Establish the AppKit/pboard connection before advertising readiness.
    // changeCount reads metadata only; promised data stays request-driven.
    (void)NSPasteboard.generalPasteboard.changeCount;
    armServerDeadline(NO);
    if (fputc('R', stdout) == EOF || fflush(stdout) != 0) {
        return 74;
    }

    for (;;) {
        @autoreleasepool {
            int first = fgetc(stdin);
            if (first == EOF) {
                return 125;
            }
            armServerDeadline(YES);
            char requestBytes[16384];
            requestBytes[0] = (char)first;
            if (fgets(requestBytes + 1, sizeof(requestBytes) - 1, stdin) == NULL) {
                return 65;
            }
            size_t length = strlen(requestBytes);
            if (length == 0 || requestBytes[length - 1] != '\n') {
                return 65;
            }
            NSData *requestData = [NSData dataWithBytes:requestBytes length:length];
            id decoded = [NSJSONSerialization JSONObjectWithData:requestData options:0 error:nil];
            if (![decoded isKindOfClass:NSDictionary.class]) {
                return 65;
            }
            NSData *payload = nil;
            int status = preparePlainText(decoded, YES, &payload);
            if (status != 0 && status != kImagePayloadStatus &&
                status != kOversizedImageStatus && status != kIneligibleStatus) {
                return status;
            }
            // A status byte and network-order byte count precede UTF-8 data.
            // The receiver validates both before allocating the bounded payload.
            uint8_t responseStatus = (uint8_t)status;
            uint32_t responseSize = htonl((uint32_t)payload.length);
            if (fwrite(&responseStatus, 1, 1, stdout) != 1 ||
                fwrite(&responseSize, 1, sizeof(responseSize), stdout) != sizeof(responseSize) ||
                (payload.length > 0 && fwrite(payload.bytes, 1, payload.length, stdout) != payload.length) ||
                fflush(stdout) != 0) {
                return 74;
            }
            armServerDeadline(NO);
        }
    }
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        NSMutableArray<NSString *> *arguments = [NSMutableArray arrayWithCapacity:(NSUInteger)argc];
        for (int index = 0; index < argc; index++) {
            [arguments addObject:[NSString stringWithUTF8String:argv[index]] ?: @""];
        }
        if ([arguments containsObject:kServerMode]) {
            return runServer();
        }
        if (![arguments containsObject:kWorkerMode]) {
            return 64;
        }
        return runWorker(arguments);
    }
}
