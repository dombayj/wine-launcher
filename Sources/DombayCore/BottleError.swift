import Foundation

/// Why a bottle name was refused.
public enum BottleNameProblem: Equatable, Sendable {
    case empty
    case surroundingWhitespace
    case containsPathSeparator
    case containsColon
    case dotOrDotDot
    case leadingDot
    case controlCharacter
    case tooLong
}

/// Things that can go wrong with bottles. `description` is a plain sentence
/// that can be shown to the user as it is.
public enum BottleError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case invalidName(String, BottleNameProblem)
    case alreadyExists(String)
    case cannotCreate(String, reason: String)
    case cannotReadBottlesFolder(reason: String)
    case notInBottlesFolder
    case notABottleFolder(String)
    case cannotCheckBottle(String, reason: String)
    case cannotMoveToTrash(String, reason: String)

    public var description: String {
        switch self {
        case .invalidName(_, let problem):
            switch problem {
            case .empty:
                return "The bottle needs a name."
            case .surroundingWhitespace:
                return "The bottle name cannot start or end with a space."
            case .containsPathSeparator:
                return "The bottle name cannot contain a slash (/ or \\)."
            case .containsColon:
                return "The bottle name cannot contain a colon (:), because Finder shows it as a slash."
            case .dotOrDotDot:
                return "The bottle name cannot be \".\" or \"..\"."
            case .leadingDot:
                return "The bottle name cannot start with a dot."
            case .controlCharacter:
                return "The bottle name cannot contain control characters such as line breaks or tabs."
            case .tooLong:
                return "The bottle name is too long. Use a shorter name."
            }
        case .alreadyExists(let name):
            return "A bottle named \"\(name)\" already exists. Names are not case-sensitive. Pick a different name."
        case .cannotCreate(let name, let reason):
            return "The bottle \"\(name)\" could not be created: \(reason)"
        case .cannotReadBottlesFolder(let reason):
            return "The bottles folder could not be read: \(reason)"
        case .notInBottlesFolder:
            return "That folder is not directly inside the bottles folder, so it was not touched."
        case .notABottleFolder(let name):
            return "\"\(name)\" is not a regular bottle folder (it is missing, a file or a link), so it was not touched."
        case .cannotCheckBottle(let name, let reason):
            return "The bottle \"\(name)\" could not be checked, so it was not touched: \(reason)"
        case .cannotMoveToTrash(let name, let reason):
            return "The bottle \"\(name)\" could not be moved to the Trash: \(reason)"
        }
    }

    public var errorDescription: String? { description }
}
