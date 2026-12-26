import Foundation

/// What the phone's owner can choose to share. Both are off until the owner turns them on.
public enum SharingScope: String, Codable, CaseIterable, Sendable {
    case observations, questions
}

/// A value that breaks the contract. The associated text names the field, never its content.
public struct InvalidEvidence: Error, Equatable {
    public let field: String
}

private func require(_ condition: Bool, _ field: String) throws {
    guard condition else { throw InvalidEvidence(field: field) }
}

private func isLabel(_ text: String) -> Bool {
    (1...32).contains(text.utf8.count) && text.first != " " && text.last != " "
        && text.utf8.allSatisfy { (97...122).contains($0) || $0 == 32 }
}

private func hasControlCharacters(_ text: String, allowing allowed: Set<Unicode.Scalar> = []) -> Bool {
    text.unicodeScalars.contains { $0.properties.generalCategory == .control && !allowed.contains($0) }
}

private let unixSeconds = 0.0..<253_402_300_799

/// Top-left origin, normalized [x1, y1, x2, y2] with a positive area.
public struct NormalizedBox: Codable, Hashable, Sendable {
    public let values: [Float]

    public init(_ values: [Float]) throws {
        try require(values.count == 4 && values.allSatisfy { (0...1).contains($0) }
                    && values[0] < values[2] && values[1] < values[3], "box")
        self.values = values
    }

    public init(from decoder: any Decoder) throws {
        try self.init(decoder.singleValueContainer().decode([Float].self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(values)
    }
}

public struct ObservedObject: Codable, Hashable, Sendable {
    public let label: String
    public let confidence: Float
    public let box: NormalizedBox

    public init(label: String, confidence: Float, box: NormalizedBox) throws {
        try require(isLabel(label), "label")
        try require(confidence > 0 && confidence <= 1, "confidence")
        self.label = label
        self.confidence = confidence
        self.box = box
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(label: values.decode(String.self, forKey: .label),
                      confidence: values.decode(Float.self, forKey: .confidence),
                      box: values.decode(NormalizedBox.self, forKey: .box))
    }
}

/// One completed inference. An empty list means the detector ran and found nothing.
/// The type has no field for an image, a description, a device or an account.
public struct Observation: Codable, Hashable, Sendable {
    public static let objectLimit = 12
    public let id: UUID
    /// Unix seconds when the camera captured the frame. Retries keep the original time.
    public let capturedAt: TimeInterval
    public let objects: [ObservedObject]

    public init(id: UUID, capturedAt: TimeInterval, objects: [ObservedObject]) throws {
        try require(unixSeconds.contains(capturedAt), "capturedAt")
        try require(objects.count <= Self.objectLimit, "objects")
        self.id = id
        self.capturedAt = capturedAt
        self.objects = objects
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: values.decode(UUID.self, forKey: .id),
                      capturedAt: values.decode(TimeInterval.self, forKey: .capturedAt),
                      objects: values.decode([ObservedObject].self, forKey: .objects))
    }
}

/// A question the owner typed. Not a transcript and not a saved conversation.
public struct Question: Codable, Hashable, Sendable {
    public let text: String

    public init(_ text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        try require((1...1000).contains(trimmed.utf8.count) && !hasControlCharacters(trimmed), "question")
        self.text = trimmed
    }

    public init(from decoder: any Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }
}

/// Part of the camera frame. This is never a room position.
public enum FrameRegion: String, Codable, Sendable {
    case topLeft = "top left", top, topRight = "top right"
    case left, center, right
    case bottomLeft = "bottom left", bottom, bottomRight = "bottom right"
}

/// Saved evidence for a past observation. A matching label does not prove it is the same object.
public struct Sighting: Codable, Hashable, Sendable {
    public let observationID: UUID
    public let seenAt: TimeInterval
    public let label: String
    public let confidence: Float
    public let box: NormalizedBox
    public let region: FrameRegion
    public let near: [String]

    public init(observationID: UUID, seenAt: TimeInterval, label: String, confidence: Float,
                box: NormalizedBox, region: FrameRegion, near: [String]) throws {
        try require(unixSeconds.contains(seenAt), "seenAt")
        try require(isLabel(label), "label")
        try require(confidence > 0 && confidence <= 1, "confidence")
        try require(near.count <= 4 && near.allSatisfy(isLabel), "near")
        self.observationID = observationID
        self.seenAt = seenAt
        self.label = label
        self.confidence = confidence
        self.box = box
        self.region = region
        self.near = near
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(observationID: values.decode(UUID.self, forKey: .observationID),
                      seenAt: values.decode(TimeInterval.self, forKey: .seenAt),
                      label: values.decode(String.self, forKey: .label),
                      confidence: values.decode(Float.self, forKey: .confidence),
                      box: values.decode(NormalizedBox.self, forKey: .box),
                      region: values.decode(FrameRegion.self, forKey: .region),
                      near: values.decode([String].self, forKey: .near))
    }
}

/// The type cannot express a current location. The Mac only knows about past frames.
public struct Answer: Codable, Hashable, Sendable {
    public enum Finding: Hashable, Sendable {
        case lastSeen(Sighting)
        /// Two to four matches from the newest frame. Ask the owner to choose.
        case ambiguous([Sighting])
        case unknown
        case unsupported
    }

    public let text: String
    public let finding: Finding

    public init(text: String, finding: Finding) throws {
        try require((1...2000).contains(text.utf8.count) && !hasControlCharacters(text, allowing: ["\n"]), "answer")
        if case .ambiguous(let choices) = finding { try require((2...4).contains(choices.count), "candidates") }
        self.text = text
        self.finding = finding
    }

    private enum CodingKeys: String, CodingKey { case text, status, sightings }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let sightings = try values.decode([Sighting].self, forKey: .sightings)
        let finding: Finding
        switch try (values.decode(String.self, forKey: .status), sightings.count) {
        case ("last_seen", 1): finding = .lastSeen(sightings[0])
        case ("ambiguous", _): finding = .ambiguous(sightings)
        case ("unknown", 0): finding = .unknown
        case ("unsupported", 0): finding = .unsupported
        default: throw InvalidEvidence(field: "status")
        }
        try self.init(text: values.decode(String.self, forKey: .text), finding: finding)
    }

    public func encode(to encoder: any Encoder) throws {
        let (status, sightings): (String, [Sighting]) = switch finding {
        case .lastSeen(let sighting): ("last_seen", [sighting])
        case .ambiguous(let choices): ("ambiguous", choices)
        case .unknown: ("unknown", [])
        case .unsupported: ("unsupported", [])
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        try container.encode(status, forKey: .status)
        try container.encode(sightings, forKey: .sightings)
    }
}
