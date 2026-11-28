import Foundation
#if os(macOS)
import AppKit
#endif

/// A photo's title, caption and keywords in Photos. In photos-details.json, for each photo: what Photos held when
/// the app last read or wrote it, and what the app last tried to write there.
struct PhotoDetails: Codable, Equatable {
    var title: String
    var caption: String
    /// The keywords this app added (yours are never recorded or removed).
    var keywords: [String]
    /// Whether the title and caption in Photos are the app's (false: you typed them, or the camera did).
    var ours: Bool?
    /// What the app last tried to write, so it doesn't try again until the painting's details change.
    var wantedTitle: String?
    var wantedCaption: String?

    init(title: String, caption: String, keywords: [String], ours: Bool? = nil) {
        (self.title, self.caption, self.keywords, self.ours) = (title, caption, keywords, ours)
    }

    static let none = PhotoDetails(title: "", caption: "", keywords: [])

    /// Text cameras put in a photo's description, which Photos shows as its title or caption.
    static let cameraText: Set<String> = [
        "olympus digital camera", "sony dsc", "digital camera", "kodak digital still camera", "minolta digital camera",
        "samsung", "default", "exif_jpeg_picture", "leica", "picasa", "image", "lg", "huawei", "dji", "dcim",
    ]

    /// The text, or "" when it's only what a camera wrote ("OLYMPUS DIGITAL CAMERA", "IMG_1234").
    static func meaningful(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cameraText.contains(t.lowercased()) { return "" }
        if t.range(of: #"^(IMG|DSC|DSCN|DSCF|P|PXL|_MG|MVIMG)[_-]?\d+([._-]\w+)?$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return ""
        }
        return t
    }
}

/// Mac only: writes each identified painting's title, artist, year and museum to its photos in Photos (title,
/// caption and keywords), where iCloud Photos carries them to your other devices. Apple gives iPhone and iPad
/// apps no way to do this; on the Mac it goes through the Photos app's scripting.
///
/// Only paintings you confirmed are written (an automatic match can be wrong). A title
/// or caption you wrote yourself is never replaced, and keywords you added are kept: the app changes only what is
/// empty or what it wrote itself (remembered in photos-details.json).
extension Library {
    /// Writes the details shortly, after changes have settled.
    func scheduleDetailsToPhotos(after delay: Double = 3) {
        #if os(macOS)
        guard writeDetailsToPhotos else { return }
        // A write under way finishes, and runs again after for what changed meanwhile.
        if writingDetails { writeDetailsAgain = true; return }
        detailsTask?.cancel()
        detailsTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self else { return }
            self.writingDetails = true
            await self.writeDetailsToPhotosNow()
            self.writingDetails = false
            if self.writeDetailsAgain {
                self.writeDetailsAgain = false
                self.scheduleDetailsToPhotos()
            }
        }
        #endif
    }

    /// What a photo should carry: the details of the painting it shows, if you confirmed it.
    func wantedDetails(for id: String) -> PhotoDetails? {
        guard let i = identity(of: id), i.status == .confirmed else { return nil }
        return details(of: i)
    }

    /// The title, caption and keywords for an identification.
    private func details(of i: Identification) -> PhotoDetails? {
        guard let title = i.title?.trimmingCharacters(in: .whitespaces), !title.isEmpty else { return nil }
        func clean(_ s: String?) -> String? {
            guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
            return s
        }
        let byline = [clean(i.artist), clean(i.year)].compactMap { $0 }.joined(separator: ", ")
        let caption = [byline.isEmpty ? nil : byline, clean(i.museum)].compactMap { $0 }.joined(separator: ". ")
        let keywords = [clean(i.artist), clean(i.museum)].compactMap { $0 }
        return PhotoDetails(title: title, caption: caption, keywords: keywords)
    }

    /// Reads the titles and captions in Photos (after changes there have settled), takes any you typed there as
    /// the painting's details, then writes the app's details where they're missing.
    func scheduleReadFromPhotos(after delay: Double = 5) {
        #if os(macOS)
        guard writeDetailsToPhotos else { return }
        readTask?.cancel()
        readTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self else { return }
            self.readDetailsFromPhotos()
            self.scheduleDetailsToPhotos(after: 0)
        }
        #endif
    }

    /// The artist, year and museum in a caption: the app's own form ("Artist, 1851. Museum"), on separate lines,
    /// or just an artist.
    nonisolated static func parseCaption(_ caption: String) -> (artist: String?, year: String?, museum: String?) {
        func clean(_ s: Substring) -> String? {
            let t = s.trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:-–—\t"))
            return t.isEmpty ? nil : t
        }
        let lines = caption.split(whereSeparator: \.isNewline).compactMap { clean($0) }
        guard let first = lines.first else { return (nil, nil, nil) }
        var text = lines.count > 1 ? first : caption.trimmingCharacters(in: .whitespacesAndNewlines)
        var museum: String? = lines.count > 1 ? lines.dropFirst().joined(separator: ", ") : nil
        var year: String?
        if let range = text.range(of: #"(c\.\s*|ca\.\s*|circa\s+)?\d{3,4}(s|\s*[–-]\s*\d{2,4})?"#, options: .regularExpression) {
            year = clean(text[range])
            let after = clean(text[range.upperBound...])
            if museum == nil { museum = after }
            text = String(text[..<range.lowerBound])
        } else if museum == nil, let dot = text.range(of: ". ", options: .backwards) {
            // "Artist. Museum", unless the dot ends an initial ("J. M. W. Turner").
            let before = text[..<dot.lowerBound]
            let lastWord = before.split(separator: " ").last ?? ""
            if lastWord.count > 1 {
                museum = clean(text[dot.upperBound...])
                text = String(before)
            }
        }
        return (clean(Substring(text)), year, museum)
    }

    #if os(macOS)
    /// Takes the titles and captions you type in Photos as the paintings' details (confirmed). Text the camera
    /// wrote ("OLYMPUS DIGITAL CAMERA") is ignored.
    private func readDetailsFromPhotos() {
        guard let albumID else { return }
        let rs = "character id 30", us = "character id 31"
        let source = """
            tell application "Photos"
                set a to album id \(Self.quoted(albumID))
                set ids to id of every media item of a
                set ns to name of every media item of a
                set ds to description of every media item of a
            end tell
            set out to ""
            repeat with i from 1 to count of ids
                set t to item i of ns
                if t is missing value then set t to ""
                set d to item i of ds
                if d is missing value then set d to ""
                set out to out & (item i of ids) & \(us) & t & \(us) & d & \(rs)
            end repeat
            return out
            """
        var error: NSDictionary?
        let output = NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error { NSLog("PaintingExhibit: reading details from Photos failed: %@", error) }
        guard let result = output?.stringValue else {
            if let error, (error[NSAppleScript.errorNumber] as? Int) == -1743 {
                lastError = "Painting Exhibit isn't allowed to control Photos. Allow it in System Settings › Privacy & Security › Automation."
            }
            return
        }
        var changed = false
        for record in result.split(separator: "\u{1E}") {
            let fields = record.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 3 else { continue }
            let id = fields[0]
            guard paintings.contains(where: { $0.id == id }) else { continue }
            let title = PhotoDetails.meaningful(fields[1]), caption = PhotoDetails.meaningful(fields[2])
            let seen = detailsWritten[id]
            // Unchanged since the app last read or wrote it.
            if let seen, PhotoDetails.meaningful(seen.title) == title, PhotoDetails.meaningful(seen.caption) == caption { continue }
            var record = seen ?? PhotoDetails(title: "", caption: "", keywords: [])
            (record.title, record.caption) = (title, caption)
            record.ours = title == record.wantedTitle && caption == record.wantedCaption
            defer { detailsWritten[id] = record }
            let known = identity(of: id)
            // Text that was in Photos before the app first looked never overrides a painting you confirmed: only
            // a title you type (or change) in Photos from then on counts. Nor does a title you clear.
            guard !title.isEmpty, seen != nil || known?.status != .confirmed else { continue }
            let parsed = Self.parseCaption(caption)
            let same = known?.status == .confirmed && known?.title == title
                && (caption.isEmpty || (known?.artist == parsed.artist && known?.year == parsed.year && known?.museum == parsed.museum))
            guard !same else { continue }
            // A caption left empty keeps what's already known about the painting under that title.
            let keep = caption.isEmpty && known?.title == title
            setDetails(title: title,
                       artist: (keep ? known?.artist : parsed.artist) ?? "",
                       year: (keep ? known?.year : parsed.year) ?? "",
                       museum: (keep ? known?.museum : parsed.museum) ?? "", for: id)
            changed = true
        }
        if changed { regroup() }
        saveDetailsWritten()
    }

    private static func quoted(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private func writeDetailsToPhotosNow() async {
        // The first build also wrote automatic matches; take those away again (once), where they're unchanged.
        let sweepKey = "detailsMatchesCleared"
        let sweep = !UserDefaults.standard.bool(forKey: sweepKey)
        var written: [(String, PhotoDetails, PhotoDetails?)] = [], cleared: [(String, PhotoDetails, PhotoDetails?)] = []
        for p in paintings {
            if let wanted = wantedDetails(for: p.id) {
                let old = detailsWritten[p.id]
                // Already tried with these details, and Photos holds the app's text or yours (not left empty).
                if let old, old.wantedTitle == wanted.title, old.wantedCaption == wanted.caption,
                   old.keywords == wanted.keywords,
                   old.ours == true || !PhotoDetails.meaningful(old.title).isEmpty { continue }
                // Already says this (the app's text, or yours saying the same).
                if let old, old.title == wanted.title, old.keywords == wanted.keywords,
                   Self.parseCaption(old.caption) == Self.parseCaption(wanted.caption) { continue }
                written.append((p.id, wanted, old))
            } else if let old = detailsWritten[p.id], old.ours != false || !old.keywords.isEmpty {
                cleared.append((p.id, .none, old))
            } else if sweep, let i = identity(of: p.id), i.status == .matched, let old = details(of: i) {
                cleared.append((p.id, .none, old))
            }
        }
        let todo = written + cleared
        guard !todo.isEmpty else {
            UserDefaults.standard.set(true, forKey: sweepKey)
            return
        }
        detailsDone = 0
        detailsTotal = todo.count
        defer { detailsTotal = 0 }
        var finished = true
        for (id, details, old) in todo {
            if !writeDetailsToPhotos { finished = false; break }
            switch Self.write(details, over: old, to: id) {
            case .failure(let message):
                if message.contains("-1743") || message.lowercased().contains("not allowed") {
                    lastError = "Painting Exhibit isn't allowed to control Photos. Allow it in System Settings › Privacy & Security › Automation, then turn Write details to Photos off and on."
                    finished = false
                    break
                }
                // A photo no longer in Photos: forget it and go on.
                detailsWritten[id] = nil
            case .success(let now):
                // What Photos holds now, and what was asked for.
                var record = PhotoDetails(title: now.title, caption: now.caption, keywords: details.keywords,
                                          ours: now.title == details.title && now.caption == details.caption)
                record.wantedTitle = details.title
                record.wantedCaption = details.caption
                detailsWritten[id] = details == .none && now.title.isEmpty && now.caption.isEmpty ? nil : record
            }
            detailsDone += 1
            saveDetailsWritten()
            await Task.yield()
        }
        saveDetailsWritten()
        if finished { UserDefaults.standard.set(true, forKey: sweepKey) }
    }

    private func saveDetailsWritten() {
        if let data = try? JSONEncoder().encode(detailsWritten) { try? data.write(to: detailsURL, options: .atomic) }
    }

    /// Writes one photo's details through Photos' scripting. The title and caption are set only when empty, only
    /// what the camera wrote, or still what this app wrote before; the app's old keywords are swapped for the new
    /// ones and yours are kept. Returns the title and caption Photos then holds, or an error message.
    private static func write(_ new: PhotoDetails, over old: PhotoDetails?,
                              to id: String) -> Result<(title: String, caption: String), WriteError> {
        func text(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        func list(_ items: [String]) -> String { "{" + items.map(text).joined(separator: ", ") + "}" }
        let old = old ?? .none
        // Text that isn't the app's is never matched, so it's never replaced.
        let ours = old.ours != false
        let oldTitle = ours && !old.title.isEmpty ? old.title : "\u{1}", oldCaption = ours && !old.caption.isEmpty ? old.caption : "\u{1}"
        let camera = list(Array(PhotoDetails.cameraText))
        let source = """
            tell application "Photos"
                set m to media item id \(text(id))
                set t to name of m
                if t is missing value then set t to ""
                if t is "" or (count of words of t) is 0 or t is \(text(oldTitle)) or t is in \(camera) then set name of m to \(text(new.title))
                set d to description of m
                if d is missing value then set d to ""
                if d is "" or (count of words of d) is 0 or d is \(text(oldCaption)) or d is in \(camera) then set description of m to \(text(new.caption))
                set k to keywords of m
                if k is missing value then set k to {}
                set kept to {}
                repeat with x in k
                    set x to x as text
                    if x is not in \(list(old.keywords)) and x is not in kept then set end of kept to x
                end repeat
                repeat with x in \(list(new.keywords))
                    set x to x as text
                    if x is not in kept then set end of kept to x
                end repeat
                set keywords of m to kept
                set t to name of m
                if t is missing value then set t to ""
                set d to description of m
                if d is missing value then set d to ""
                return t & (character id 31) & d
            end tell
            """
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error {
            let number = error[NSAppleScript.errorNumber] as? Int ?? 0
            return .failure(WriteError(message: "\(number): \(error[NSAppleScript.errorMessage] as? String ?? "unknown error")"))
        }
        let parts = (result?.stringValue ?? "").split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
        return .success((parts.first ?? "", parts.count > 1 ? parts[1] : ""))
    }

    struct WriteError: Error {
        let message: String
        func contains(_ s: String) -> Bool { message.contains(s) }
        func lowercased() -> String { message.lowercased() }
    }
    #endif
}
