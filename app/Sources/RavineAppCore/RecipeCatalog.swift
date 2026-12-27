import RavineClient

// What the app shows of the recipes Ravine keeps (`made-from-a-recipe`, `recipe-stored-by-ravine`), as
// `ravine` reads them. Whether a computer can be made from one is the preflight `ravine` runs when it is
// asked to make one.

/// What a new computer starts from.
public enum ComputerSource: Hashable, Sendable {
    /// The base system and nothing added (`blank-computer`).
    case blank
    /// A registered recipe, by its name.
    case recipe(String)

    /// What the dialog calls a computer no recipe set up.
    public static let blankTitle = "Blank Ubuntu"

    public var recipeName: String? {
        switch self {
        case .blank: nil
        case .recipe(let name): name
        }
    }
}

/// A package a recipe adds, with the exact version its lock pins.
public struct RecipeItem: Equatable, Sendable, Decodable {
    public let name: String
    public let version: String
}

/// One line of what the dialog shows of a recipe before a computer is made from it.
public struct RecipeSummaryRow: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        case system, packages, hosts, secrets
    }

    public let kind: Kind
    public let title: String
    public let values: [String]

    public var id: Kind { kind }

    /// The values on one line; what the recipe leaves out is said, never left blank.
    public var text: String {
        values.isEmpty ? "None" : values.joined(separator: ", ")
    }
}

/// A recipe registered with Ravine.
public struct RecipeEntry: Equatable, Sendable, Identifiable, Decodable {
    public let name: String
    public let system: String
    public let packages: [RecipeItem]
    /// The hosts a computer made from it may reach.
    public let allowedHosts: [String]
    /// The secrets it needs: named here, attached by the person.
    public let requiredSecrets: [String]

    public var id: String { name }

    /// What the dialog shows of it, in this order.
    public var summary: [RecipeSummaryRow] {
        [
            RecipeSummaryRow(kind: .system, title: "System", values: [system]),
            RecipeSummaryRow(kind: .packages, title: "Packages", values: packages.map { "\($0.name) \($0.version)" }),
            RecipeSummaryRow(kind: .hosts, title: "Allowed hosts", values: allowedHosts),
            RecipeSummaryRow(kind: .secrets, title: "Secrets needed", values: requiredSecrets),
        ]
    }
}

/// The recipes registered in one data directory, by name. One that does not read is left out:
/// `ravine recipe list` says what is wrong with it.
public struct RecipeCatalog: Equatable, Sendable, Decodable {
    public var recipes: [RecipeEntry] = []
    /// The names of those an earlier Ravine registered: no computer is made from one until it is
    /// registered again.
    public var earlierRavine: [String] = []

    static func read(dataDirectory: String) -> RecipeCatalog {
        (try? readRecipes(RecipeCatalog.self, dataDirectory: dataDirectory)) ?? RecipeCatalog()
    }
}
