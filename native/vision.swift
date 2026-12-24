import Foundation
import Vision
import ImageIO
import PDFKit
import AVFoundation

// All exports are C ABI. Every call returns a malloc'd JSON string (free with vision_free).
// Errors never cross the FFI boundary: they come back as {"ok":false,"error":...}.
// Every export runs in its own autoreleasepool: the Bun processes that call them (src/worker.ts) never drain one.

private func json(_ obj: [String: Any]) -> UnsafeMutablePointer<CChar>? {
    let data = (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data("{\"ok\":false,\"error\":\"encode\"}".utf8)
    return strdup(String(decoding: data, as: UTF8.self))
}

private func fail(_ msg: String) -> UnsafeMutablePointer<CChar>? { json(["ok": false, "error": msg]) }

private func box(_ r: CGRect) -> [String: Double] {
    ["x": r.origin.x, "y": r.origin.y, "w": r.size.width, "h": r.size.height] // normalized 0-1, origin bottom-left
}

@_cdecl("vision_free")
public func vision_free(_ p: UnsafeMutablePointer<CChar>?) { free(p) }

@_cdecl("vision_capabilities")
public func vision_capabilities() -> UnsafeMutablePointer<CChar>? { autoreleasepool {
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    let langs = (try? req.supportedRecognitionLanguages()) ?? []
    let v = ProcessInfo.processInfo.operatingSystemVersion
    return json(["ok": true, "result": [
        "os": "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
        "ocr": ["levels": ["fast", "accurate"], "languages": langs],
    ]])
} }

private func parseOpts(_ optsJSON: UnsafePointer<CChar>?) -> [String: Any] {
    guard let optsJSON, let o = try? JSONSerialization.jsonObject(with: Data(String(cString: optsJSON).utf8)) as? [String: Any] else { return [:] }
    return o
}

/// Largest bitmap to decode or render: 480 MB as RGBA. A small compressed file can hold a picture of any size.
private let maxPixels = 120_000_000
private let badImage = "cannot decode image (unreadable or over \(maxPixels / 1_000_000) megapixels)"

private func decode(_ bytes: UnsafePointer<UInt8>?, _ len: Int) -> CGImage? {
    guard let bytes, len > 0,
          let src = CGImageSourceCreateWithData(Data(bytes: bytes, count: len) as CFData, nil) else { return nil }
    guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int, w * h <= maxPixels
    else { return nil }
    guard let orientation = props[kCGImagePropertyOrientation] as? Int, orientation != 1 else { return CGImageSourceCreateImageAtIndex(src, 0, nil) }
    // phone photos are stored sideways with an EXIF orientation: turn them upright at full size, so boxes and masks match what viewers show
    return CGImageSourceCreateThumbnailAtIndex(src, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: max(w, h),
    ] as CFDictionary)
}

private func ocrLines(_ image: CGImage, _ opts: [String: Any]) throws -> [[String: Any]] {
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = (opts["level"] as? String) == "fast" ? .fast : .accurate
    req.usesLanguageCorrection = (opts["correction"] as? Bool) ?? true
    if let langs = opts["languages"] as? [String], !langs.isEmpty {
        req.recognitionLanguages = langs
    } else {
        req.automaticallyDetectsLanguage = true
    }
    try VNImageRequestHandler(cgImage: image, options: [:]).perform([req])
    return (req.results ?? []).compactMap { obs in
        guard let top = obs.topCandidates(1).first else { return nil }
        return ["text": top.string, "confidence": top.confidence, "box": box(obs.boundingBox)]
    }
}

private func timed(_ start: Date, _ result: [String: Any]) -> UnsafeMutablePointer<CChar>? {
    json(["ok": true, "result": result, "durationMs": Int(Date().timeIntervalSince(start) * 1000)])
}

/// opts: {"level":"fast|accurate","languages":["th-TH","en-US"],"correction":true}
@_cdecl("vision_ocr")
public func vision_ocr(_ bytes: UnsafePointer<UInt8>?, _ len: Int, _ optsJSON: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? { autoreleasepool {
    guard let image = decode(bytes, len) else { return fail(badImage) }
    let start = Date()
    do {
        let lines = try ocrLines(image, parseOpts(optsJSON))
        return timed(start, [
            "text": lines.map { $0["text"] as! String }.joined(separator: "\n"),
            "lines": lines, "width": image.width, "height": image.height,
        ])
    } catch { return fail("vision: \(error.localizedDescription)") }
} }

/// opts: {"scale":2,"pages":[1,2]} plus the text options above. Pages are 1-based.
@_cdecl("vision_pdf")
public func vision_pdf(_ bytes: UnsafePointer<UInt8>?, _ len: Int, _ optsJSON: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? { autoreleasepool {
    guard let bytes, len > 0, let doc = PDFDocument(data: Data(bytes: bytes, count: len)) else { return fail("cannot read pdf") }
    let opts = parseOpts(optsJSON)
    let scale = CGFloat((opts["scale"] as? Double) ?? 2)
    guard scale > 0, scale <= 8 else { return fail("scale must be > 0 and <= 8") }
    let wanted = Set((opts["pages"] as? [Int]) ?? Array(1...max(doc.pageCount, 1)))
    let start = Date()
    var pages: [[String: Any]] = []
    for i in 0..<doc.pageCount where wanted.contains(i + 1) { autoreleasepool {
        guard let page = doc.page(at: i) else { return }
        let r = page.bounds(for: .mediaBox)
        // a page can be any size: cap its bitmap. Also keeps Int() from trapping on a broken box
        let pw = r.width * scale, ph = r.height * scale
        guard pw >= 1, ph >= 1, pw * ph <= CGFloat(maxPixels) else {
            pages.append(["page": i + 1, "error": "page is \(r.width)x\(r.height) pt: cannot render it at scale \(scale)"]); return
        }
        let w = Int(pw), h = Int(ph)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { pages.append(["page": i + 1, "error": "cannot allocate a \(w)x\(h) bitmap"]); return }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: ctx)
        guard let img = ctx.makeImage() else { return }
        do {
            let lines = try ocrLines(img, opts)
            pages.append(["page": i + 1, "text": lines.map { $0["text"] as! String }.joined(separator: "\n"), "lines": lines])
        } catch { pages.append(["page": i + 1, "error": error.localizedDescription]) }
    } }
    return timed(start, ["pageCount": doc.pageCount, "pages": pages])
} }

@_cdecl("vision_barcode")
public func vision_barcode(_ bytes: UnsafePointer<UInt8>?, _ len: Int) -> UnsafeMutablePointer<CChar>? { autoreleasepool {
    guard let image = decode(bytes, len) else { return fail(badImage) }
    let start = Date()
    let req = VNDetectBarcodesRequest()
    do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([req]) }
    catch { return fail("vision: \(error.localizedDescription)") }
    let codes: [[String: Any]] = (req.results ?? []).map {
        ["payload": $0.payloadStringValue ?? NSNull(), "symbology": $0.symbology.rawValue, "confidence": $0.confidence, "box": box($0.boundingBox)]
    }
    return timed(start, ["barcodes": codes])
} }

/// Runs one of Vision's async Swift requests to the end: the C exports are synchronous.
private func waitFor(_ body: @escaping () async throws -> [String: Any]) throws -> [String: Any] {
    let sem = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var out: Result<[String: Any], Error> = .failure(NSError(domain: "vision", code: 0))
    nonisolated(unsafe) let work = body
    Task.detached {
        do { out = .success(try await work()) } catch { out = .failure(error) }
        sem.signal()
    }
    sem.wait()
    return try out.get()
}

@available(macOS 26.0, *)
private func recognizeDocument(_ image: CGImage, _ opts: [String: Any]) async throws -> [String: Any] {
    var req = RecognizeDocumentsRequest()
    if let langs = opts["languages"] as? [String], !langs.isEmpty {
        req.textRecognitionOptions.automaticallyDetectLanguage = false
        req.textRecognitionOptions.recognitionLanguages = langs.map { Locale.Language(identifier: $0) }
    }
    let docs = try await req.perform(on: image, orientation: nil)

    func text(_ c: DocumentObservation.Container) -> String { c.text.transcript }
    return ["documents": docs.map { d -> [String: Any] in
        let c = d.document
        return [
            "title": c.title?.transcript ?? NSNull(),
            "text": c.text.transcript,
            "paragraphs": c.paragraphs.map { $0.transcript },
            "tables": c.tables.map { t in
                t.rows.map { row in row.map { cell in text(cell.content) } }
            },
            "lists": c.lists.map { l in
                l.items.map { ["marker": $0.markerString, "text": $0.itemString] }
            },
            "barcodes": c.barcodes.map { b -> [String: Any] in ["payload": (b.payloadString as Any?) ?? NSNull(), "symbology": String(describing: b.symbology)] },
            "confidence": d.confidence,
        ]
    }]
}

/// Structured document parsing (tables, lists, paragraphs). macOS 26+.
@_cdecl("vision_document")
public func vision_document(_ bytes: UnsafePointer<UInt8>?, _ len: Int, _ optsJSON: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? { autoreleasepool {
    guard let image = decode(bytes, len) else { return fail(badImage) }
    guard #available(macOS 26.0, *) else { return fail("RecognizeDocumentsRequest needs macOS 26+") }
    let opts = parseOpts(optsJSON)
    let start = Date()
    do { return timed(start, try waitFor { try await recognizeDocument(image, opts) }) }
    catch { return fail("vision: \(error.localizedDescription)") }
} }

@_cdecl("vision_version")
public func vision_version() -> UnsafeMutablePointer<CChar>? { autoreleasepool {
    let v = ProcessInfo.processInfo.operatingSystemVersion
    let fw = Bundle(for: VNRequest.self)
    var build = [CChar](repeating: 0, count: 64); var size = build.count
    sysctlbyname("kern.osversion", &build, &size, nil, 0)
    var model = [CChar](repeating: 0, count: 64); var msize = model.count
    sysctlbyname("hw.model", &model, &msize, nil, 0)
    return json(["ok": true, "result": [
        "macos": ["version": "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)", "build": String(cString: build), "arch": "arm64", "model": String(cString: model)],
        "vision": [
            "framework": fw.infoDictionary?["CFBundleShortVersionString"] ?? NSNull(),
            "build": fw.infoDictionary?["CFBundleVersion"] ?? NSNull(),
            "textRecognitionRevision": VNRecognizeTextRequest.currentRevision,
            "documentRequest": { if #available(macOS 26.0, *) { return true } else { return false } }(),
        ],
    ]])
} }

// ---- phase 2: generic dispatcher --------------------------------------------------------------

private func pt(_ p: CGPoint) -> [String: Double] { ["x": p.x, "y": p.y] }

private func png(_ buf: CVPixelBuffer) -> String? {
    let ci = CIImage(cvPixelBuffer: buf)
    return CIContext().pngRepresentation(of: ci, format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())?.base64EncodedString()
}

private func poseJSON<K: Hashable & RawRepresentable>(_ pts: [K: VNRecognizedPoint], _ minConf: Float) -> [String: Any] where K.RawValue == VNRecognizedPointKey {
    var out: [String: Any] = [:]
    for (k, p) in pts where p.confidence >= minConf {
        out[k.rawValue.rawValue] = ["x": p.location.x, "y": p.location.y, "confidence": p.confidence]
    }
    return out
}

// Faces, people and animals use Vision's Swift requests: the newer models (macOS 27) are not offered through the VN classes.
// A request without an explicit revision uses the newest model of the running macOS.

/// The new models fail to load ("ANSTErrorDomain error 5") while macOS's compiled-model cache is damaged, which happens when
/// several processes compile them at the same moment. The previous model does not depend on that cache.
private func perform<R: ImageProcessingRequest>(_ request: R, orElse previous: R, on image: CGImage) async throws -> R.Result {
    do { return try await request.perform(on: image) } catch {
        fputs("\(R.self): newest model failed, using the previous one: \(error)\n", stderr)
        return try await previous.perform(on: image)
    }
}

private func detectFaces(_ image: CGImage) async throws -> [String: Any] {
    let boxes = try await perform(DetectFaceRectanglesRequest(), orElse: DetectFaceRectanglesRequest(.revision3), on: image)
    if boxes.isEmpty { return ["faces": []] }
    // box model 4 reports roll with the opposite sign; the API keeps + = counter-clockwise
    var rollSign = 1.0
    if case .detectFaceRectanglesRequest(let revision)? = boxes[0].originatingRequestDescriptor, revision > .revision3 { rollSign = -1 }
    // landmark model 4 returns one meaningless point for many small faces (macOS 27.3.1), so landmarks stay on 3
    var marks = DetectFaceLandmarksRequest(.revision3); marks.inputFaceObservations = boxes
    let found = try await marks.perform(on: image)
    // score the same faces (not a second, independently ordered detection), then pair them by box
    var quality = DetectFaceCaptureQualityRequest(); quality.inputFaceObservations = found
    let scored = try await quality.perform(on: image)
    let gap = { (a: CGRect, b: CGRect) in abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height) }
    let confidence = Dictionary(uniqueKeysWithValues: boxes.map { ($0.uuid, $0.confidence) }) // the landmarks request resets it to 1
    let radians = { (a: Measurement<UnitAngle>) in a.converted(to: .radians).value }
    return ["faces": found.map { f -> [String: Any] in
        let rect = f.boundingBox.cgRect
        var d: [String: Any] = ["box": box(rect), "confidence": confidence[f.uuid] ?? f.confidence, "roll": rollSign * radians(f.roll), "yaw": radians(f.yaw), "pitch": radians(f.pitch)]
        let match = scored.first { $0.uuid == f.uuid } ?? scored.min { gap($0.boundingBox.cgRect, rect) < gap($1.boundingBox.cgRect, rect) }
        if let cq = match?.captureQuality { d["captureQuality"] = cq.score }
        if let l = f.landmarks { // points are relative to the face box
            let all = ["leftEye": l.leftEye, "rightEye": l.rightEye, "leftEyebrow": l.leftEyebrow, "rightEyebrow": l.rightEyebrow,
                "nose": l.nose, "noseCrest": l.noseCrest, "outerLips": l.outerLips, "innerLips": l.innerLips,
                "faceContour": l.faceContour, "leftPupil": l.leftPupil, "rightPupil": l.rightPupil]
            d["landmarks"] = all.mapValues { $0.points.map { pt($0.cgPoint) } }
        }
        return d
    }]
}

private func detectHumans(_ image: CGImage, upperBodyOnly: Bool, _ minConf: Float) async throws -> [String: Any] {
    var r = DetectHumanRectanglesRequest(), previous = DetectHumanRectanglesRequest(.revision2)
    r.upperBodyOnly = upperBodyOnly; previous.upperBodyOnly = upperBodyOnly
    let found = try await perform(r, orElse: previous, on: image).filter { $0.confidence >= minConf }
    return ["humans": found.map { ["box": box($0.boundingBox.cgRect), "confidence": $0.confidence] as [String: Any] }]
}

private func detectAnimals(_ image: CGImage) async throws -> [String: Any] {
    ["animals": try await perform(RecognizeAnimalsRequest(), orElse: RecognizeAnimalsRequest(.revision2), on: image).map { o -> [String: Any] in
        ["box": box(o.boundingBox.cgRect), "labels": o.labels.map { ["label": $0.identifier, "confidence": $0.confidence] as [String: Any] }]
    }]
}

private func run(_ op: String, _ image: CGImage, _ opts: [String: Any]) throws -> [String: Any] {
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    let minConf = Float((opts["minConfidence"] as? Double) ?? 0.1)

    switch op {
    case "face": return try waitFor { try await detectFaces(image) }
    case "human": return try waitFor { try await detectHumans(image, upperBodyOnly: (opts["upperBodyOnly"] as? Bool) ?? false, Float((opts["minConfidence"] as? Double) ?? 0)) }
    case "animal": return try waitFor { try await detectAnimals(image) }

    case "body":
        let r = VNDetectHumanBodyPoseRequest(); try handler.perform([r])
        return ["bodies": try (r.results ?? []).map { ["joints": poseJSON(try $0.recognizedPoints(.all), minConf), "confidence": $0.confidence] }]

    case "hand":
        let r = VNDetectHumanHandPoseRequest(); r.maximumHandCount = max(1, (opts["maxHands"] as? Int) ?? 2)
        try handler.perform([r])
        return ["hands": try (r.results ?? []).map { ["chirality": String(describing: $0.chirality), "joints": poseJSON(try $0.recognizedPoints(.all), minConf), "confidence": $0.confidence] }]

    case "classify":
        let r = VNClassifyImageRequest(); try handler.perform([r])
        let top = max(0, (opts["top"] as? Int) ?? 10) // prefix() traps on a negative count and would take the whole process down
        let items = (r.results ?? []).filter { $0.confidence >= minConf }.sorted { $0.confidence > $1.confidence }.prefix(top)
        return ["labels": items.map { ["label": $0.identifier, "confidence": $0.confidence] }]

    case "saliency":
        let objectness = (opts["type"] as? String) == "objectness"
        let r: VNImageBasedRequest = objectness ? VNGenerateObjectnessBasedSaliencyImageRequest() : VNGenerateAttentionBasedSaliencyImageRequest()
        try handler.perform([r])
        guard let o = r.results?.first as? VNSaliencyImageObservation else { return ["type": objectness ? "objectness" : "attention", "regions": []] }
        var out: [String: Any] = ["type": objectness ? "objectness" : "attention", "regions": (o.salientObjects ?? []).map { ["box": box($0.boundingBox), "confidence": $0.confidence] }]
        if (opts["heatmap"] as? Bool) == true { out["heatmapPng"] = png(o.pixelBuffer) as Any }
        return out

    case "mask":
        if (opts["type"] as? String) == "person" {
            let r = VNGeneratePersonSegmentationRequest(); r.qualityLevel = .accurate
            try handler.perform([r])
            guard let o = r.results?.first else { return ["maskPng": NSNull()] }
            return ["type": "person", "maskPng": png(o.pixelBuffer) as Any]
        }
        let r = VNGenerateForegroundInstanceMaskRequest(); try handler.perform([r])
        guard let o = r.results?.first else { return ["type": "foreground", "instances": 0, "maskPng": NSNull()] }
        let buf = try o.generateScaledMaskForImage(forInstances: o.allInstances, from: handler)
        return ["type": "foreground", "instances": o.allInstances.count, "maskPng": png(buf) as Any]

    case "contours":
        let r = VNDetectContoursRequest(); r.contrastAdjustment = Float((opts["contrast"] as? Double) ?? 2)
        try handler.perform([r])
        guard let o = r.results?.first else { return ["contourCount": 0, "contours": []] }
        let maxN = max(0, (opts["max"] as? Int) ?? 50)
        return ["contourCount": o.contourCount, "contours": o.topLevelContours.prefix(maxN).map { c in
            ["points": c.normalizedPoints.map { ["x": Double($0.x), "y": Double($0.y)] }, "children": c.childContourCount]
        }]

    case "horizon":
        let r = VNDetectHorizonRequest(); try handler.perform([r])
        guard let o = r.results?.first else { return ["horizon": NSNull()] }
        return ["horizon": ["angleRadians": o.angle, "angleDegrees": o.angle * 180 / .pi]]

    case "rectangles":
        let r = VNDetectRectanglesRequest(); r.maximumObservations = max(0, (opts["max"] as? Int) ?? 10)
        r.minimumConfidence = minConf; try handler.perform([r])
        return ["rectangles": (r.results ?? []).map { ["box": box($0.boundingBox), "confidence": $0.confidence,
            "corners": ["topLeft": pt($0.topLeft), "topRight": pt($0.topRight), "bottomRight": pt($0.bottomRight), "bottomLeft": pt($0.bottomLeft)]] }]

    case "page":
        let r = VNDetectDocumentSegmentationRequest(); try handler.perform([r])
        return ["documents": (r.results ?? []).map { ["box": box($0.boundingBox), "confidence": $0.confidence,
            "corners": ["topLeft": pt($0.topLeft), "topRight": pt($0.topRight), "bottomRight": pt($0.bottomRight), "bottomLeft": pt($0.bottomLeft)]] }]

    case "featureprint":
        let r = VNGenerateImageFeaturePrintRequest(); try handler.perform([r])
        guard let o = r.results?.first else { return [:] }
        return ["elementCount": o.elementCount, "elementType": String(describing: o.elementType)]

    default:
        throw NSError(domain: "vision", code: 1, userInfo: [NSLocalizedDescriptionKey: "unknown op: \(op)"])
    }
}

/// One entry point for all single-image operations.
@_cdecl("vision_run")
public func vision_run(_ op: UnsafePointer<CChar>?, _ bytes: UnsafePointer<UInt8>?, _ len: Int, _ optsJSON: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? { autoreleasepool {
    guard let op, let image = decode(bytes, len) else { return fail(badImage) }
    let start = Date()
    do { return timed(start, try run(String(cString: op), image, parseOpts(optsJSON))) }
    catch { return fail("vision: \(error.localizedDescription)") }
} }

@_cdecl("vision_similarity")
public func vision_similarity(_ a: UnsafePointer<UInt8>?, _ alen: Int, _ b: UnsafePointer<UInt8>?, _ blen: Int) -> UnsafeMutablePointer<CChar>? { autoreleasepool {
    guard let ia = decode(a, alen), let ib = decode(b, blen) else { return fail(badImage) }
    let start = Date()
    do {
        let ra = VNGenerateImageFeaturePrintRequest(), rb = VNGenerateImageFeaturePrintRequest()
        try VNImageRequestHandler(cgImage: ia, options: [:]).perform([ra])
        try VNImageRequestHandler(cgImage: ib, options: [:]).perform([rb])
        guard let fa = ra.results?.first, let fb = rb.results?.first else { return fail("no feature print") }
        var d: Float = 0
        try fa.computeDistance(&d, to: fb)
        return timed(start, ["distance": d]) // 0 = identical; larger = less similar
    } catch { return fail("vision: \(error.localizedDescription)") }
} }


// ---- TTS voice list (synthesis itself lives in tts.swift: AVSpeechSynthesizer delivers its callbacks on the main thread) ----

private func voiceJSON(_ v: AVSpeechSynthesisVoice) -> [String: Any] {
    let q: String
    switch v.quality { case .premium: q = "premium"; case .enhanced: q = "enhanced"; default: q = "default" }
    let g: String
    switch v.gender { case .male: g = "male"; case .female: g = "female"; default: g = "unspecified" }
    return ["identifier": v.identifier, "name": v.name, "language": v.language, "quality": q, "gender": g,
            "personal": v.voiceTraits.contains(.isPersonalVoice), "novelty": v.voiceTraits.contains(.isNoveltyVoice)]
}

@_cdecl("vision_voices")
public func vision_voices() -> UnsafeMutablePointer<CChar>? { autoreleasepool {
    json(["ok": true, "result": ["voices": AVSpeechSynthesisVoice.speechVoices().map(voiceJSON)]])
} }
