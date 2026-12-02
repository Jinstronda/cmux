internal import AppKit
internal import ImageIO
internal import UniformTypeIdentifiers

extension TerminalPasteboardService {
    /// Extracts the decodable image payloads from a pasteboard, in item
    /// order: direct image data first, then RTFD attachments, then a
    /// re-rendered fallback, normalizing TIFF to PNG throughout.
    func imageRepresentations(
        in pasteboard: NSPasteboard
    ) -> [(data: Data, fileExtension: String)] {
        let itemRepresentations = (pasteboard.pasteboardItems ?? [])
            .flatMap { item in
                let representations = imageRepresentations(in: item)
                if !representations.isEmpty {
                    return representations
                }
                guard itemMayContainImage(item) else {
                    return [(data: Data, fileExtension: String)]()
                }
                return pasteboardFallbackImageRepresentations(for: item)
            }
        if !itemRepresentations.isEmpty {
            return itemRepresentations
        }
        if let directImage = directImageRepresentation(in: pasteboard) {
            return [directImage]
        }
        let rtfdAttachments = rtfdAttachmentImageRepresentations(in: pasteboard)
        if !rtfdAttachments.isEmpty {
            return rtfdAttachments
        }
        if let fallbackImage = fallbackImageRepresentation(in: pasteboard) {
            return [fallbackImage]
        }
        return []
    }

    private func rtfdAttachmentImageRepresentations(
        from attributed: NSAttributedString
    ) -> [(data: Data, fileExtension: String)] {
        var results: [(data: Data, fileExtension: String)] = []
        attributed.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: attributed.length)
        ) { value, _, _ in
            guard let attachment = value as? NSTextAttachment else { return }

            if let fileWrapper = attachment.fileWrapper,
               let data = fileWrapper.regularFileContents,
               let imageRepresentation = imageAttachmentRepresentation(
                data: data,
                preferredFilename: fileWrapper.preferredFilename
               ) {
                results.append(imageRepresentation)
            }
        }

        return results
    }

    private func rtfdAttachmentImageRepresentations(
        in pasteboard: NSPasteboard
    ) -> [(data: Data, fileExtension: String)] {
        guard let attributed = attributedString(
            from: pasteboard,
            type: .rtfd,
            documentType: .rtfd
        ) else { return [] }
        return rtfdAttachmentImageRepresentations(from: attributed)
    }

    private func rtfdAttachmentImageRepresentations(
        in item: NSPasteboardItem
    ) -> [(data: Data, fileExtension: String)] {
        guard let attributed = attributedString(
            from: item,
            type: .rtfd,
            documentType: .rtfd
        ) else { return [] }
        return rtfdAttachmentImageRepresentations(from: attributed)
    }

    private func imageAttachmentRepresentation(
        data: Data,
        preferredFilename: String?
    ) -> (data: Data, fileExtension: String)? {
        let pathExtension =
            (preferredFilename as NSString?)?.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? ""
        if let type = !pathExtension.isEmpty ? UTType(filenameExtension: pathExtension) : nil,
           type.conforms(to: .image),
           let fileExtension = type.preferredFilenameExtension ?? nonEmpty(pathExtension) {
            if isTIFFType(type) {
                return normalizedPNGRepresentation(from: data)
            }
            return (data, fileExtension)
        }

        guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
              let typeIdentifier = CGImageSourceGetType(imageSource) as String?,
              let type = UTType(typeIdentifier),
              type.conforms(to: .image),
              let fileExtension = type.preferredFilenameExtension else { return nil }
        if isTIFFType(type) {
            return normalizedPNGRepresentation(from: data)
        }
        return (data, fileExtension)
    }

    private func imageDataRepresentation(
        data: Data,
        type: NSPasteboard.PasteboardType
    ) -> (data: Data, fileExtension: String)? {
        guard let utType = UTType(type.rawValue),
              utType.conforms(to: .image),
              let fileExtension = utType.preferredFilenameExtension,
              !fileExtension.isEmpty else { return nil }
        if isTIFFType(utType) {
            return normalizedPNGRepresentation(from: data)
        }
        return (data, fileExtension)
    }

    private func isImagePasteboardType(_ type: NSPasteboard.PasteboardType) -> Bool {
        if type == .png || type == .tiff { return true }
        guard let utType = UTType(type.rawValue) else { return false }
        return utType.conforms(to: .image)
    }

    private func itemMayContainImage(_ item: NSPasteboardItem) -> Bool {
        item.types.contains { $0 == .rtfd || isImagePasteboardType($0) }
    }

    private func isTIFFType(_ type: UTType) -> Bool {
        type == .tiff || type.conforms(to: .tiff)
    }

    private func encodeCGImageAsPNG(_ cgImage: CGImage) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    private func normalizedPNGRepresentation(from data: Data) -> (data: Data, fileExtension: String)? {
        // Single-pass ImageIO decode + PNG encode avoids AppKit's double/triple
        // NSImage -> tiffRepresentation -> NSBitmapImageRep transcoding.
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
           let pngData = encodeCGImageAsPNG(cgImage) {
            return (pngData, "png")
        }
        guard let bitmap = NSBitmapImageRep(data: data),
              let pngData = bitmap.representation(using: .png, properties: [:]) else { return nil }
        return (pngData, "png")
    }

    private func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func directImageRepresentation(
        in pasteboard: NSPasteboard
    ) -> (data: Data, fileExtension: String)? {
        let types = pasteboard.types ?? []
        if types.contains(.png), let pngData = pasteboard.data(forType: .png) {
            return (pngData, "png")
        }

        // Filter to image UTIs before reading bytes so non-image lazy flavors
        // (HTML/RTF/PDF/app-private) are never materialized over pboard XPC,
        // and prefer non-TIFF formats (JPEG/WebP/GIF/HEIC) before TIFF.
        var tiffCandidate: NSPasteboard.PasteboardType?
        for type in types where type != .png {
            guard let utType = UTType(type.rawValue),
                  utType.conforms(to: .image) else { continue }
            if isTIFFType(utType) {
                tiffCandidate = tiffCandidate ?? type
                continue
            }
            if let imageData = pasteboard.data(forType: type),
               let representation = imageDataRepresentation(data: imageData, type: type) {
                return representation
            }
        }
        if let tiffType = tiffCandidate,
           let imageData = pasteboard.data(forType: tiffType),
           let representation = imageDataRepresentation(data: imageData, type: tiffType) {
            return representation
        }

        return nil
    }

    private func directImageRepresentation(
        in item: NSPasteboardItem
    ) -> (data: Data, fileExtension: String)? {
        let types = item.types
        if types.contains(.png), let pngData = item.data(forType: .png) {
            return (pngData, "png")
        }

        var tiffCandidate: NSPasteboard.PasteboardType?
        for type in types where type != .png {
            guard let utType = UTType(type.rawValue),
                  utType.conforms(to: .image) else { continue }
            if isTIFFType(utType) {
                tiffCandidate = tiffCandidate ?? type
                continue
            }
            if let imageData = item.data(forType: type),
               let representation = imageDataRepresentation(data: imageData, type: type) {
                return representation
            }
        }
        if let tiffType = tiffCandidate,
           let imageData = item.data(forType: tiffType),
           let representation = imageDataRepresentation(data: imageData, type: tiffType) {
            return representation
        }

        return nil
    }

    private func fallbackImageRepresentation(
        in item: NSPasteboardItem
    ) -> (data: Data, fileExtension: String)? {
        for type in item.types {
            guard let utType = UTType(type.rawValue),
                  utType.conforms(to: .image),
                  let data = item.data(forType: type),
                  let normalized = normalizedPNGRepresentation(from: data) else { continue }
            return normalized
        }
        return nil
    }

    private func fallbackImageRepresentation(
        in pasteboard: NSPasteboard
    ) -> (data: Data, fileExtension: String)? {
        guard hasImageData(in: pasteboard),
              let image = NSImage(pasteboard: pasteboard) else { return nil }
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let pngData = encodeCGImageAsPNG(cgImage) {
            return (pngData, "png")
        }
        guard let tiffData = image.tiffRepresentation else { return nil }
        return normalizedPNGRepresentation(from: tiffData)
    }

    private func imageRepresentations(
        in item: NSPasteboardItem
    ) -> [(data: Data, fileExtension: String)] {
        if let directImage = directImageRepresentation(in: item) {
            return [directImage]
        }
        let rtfdAttachments = rtfdAttachmentImageRepresentations(in: item)
        if !rtfdAttachments.isEmpty {
            return rtfdAttachments
        }
        if let fallbackImage = fallbackImageRepresentation(in: item) {
            return [fallbackImage]
        }
        return []
    }

    private func pasteboardFallbackImageRepresentations(
        for item: NSPasteboardItem
    ) -> [(data: Data, fileExtension: String)] {
        guard let copiedItem = copiedPasteboardItem(from: item) else { return [] }

        let pasteboard = NSPasteboard(name: .init("cmux-single-image-item-\(UUID().uuidString)"))
        pasteboard.clearContents()
        defer {
            pasteboard.clearContents()
            pasteboard.releaseGlobally()
        }
        guard pasteboard.writeObjects([copiedItem]) else { return [] }

        if let directImage = directImageRepresentation(in: pasteboard) {
            return [directImage]
        }
        let rtfdAttachments = rtfdAttachmentImageRepresentations(in: pasteboard)
        if !rtfdAttachments.isEmpty {
            return rtfdAttachments
        }
        if let fallbackImage = fallbackImageRepresentation(in: pasteboard) {
            return [fallbackImage]
        }
        return []
    }

    private func copiedPasteboardItem(from item: NSPasteboardItem) -> NSPasteboardItem? {
        let copiedItem = NSPasteboardItem()
        var copiedAnyType = false

        for type in item.types {
            if let data = item.data(forType: type) {
                copiedAnyType = copiedItem.setData(data, forType: type) || copiedAnyType
                continue
            }

            if let string = item.string(forType: type) {
                copiedAnyType = copiedItem.setString(string, forType: type) || copiedAnyType
            }
        }

        return copiedAnyType ? copiedItem : nil
    }
}
