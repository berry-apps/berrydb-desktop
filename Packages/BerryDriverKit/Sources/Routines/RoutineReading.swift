/// An introspector of an engine with stored routines or triggers. It reads the
/// catalog only and runs none of them.
public protocol RoutineReading: Introspector {
    /// Those in `scope`, without their texts.
    func routines(in scope: SchemaScope) async throws -> RoutineListing
    /// Texts as the server gives them, so they can hold passwords. The caller
    /// masks them before anything else. A routine without a text has its
    /// reason in the answer. One that is not in the answer was not found on
    /// the server any more.
    func routineTexts(of routines: [RoutineID], in listing: RoutineListing) async throws -> [RoutineID: RoutineText]
}

/// An introspector of an engine that resolves the names in a routine itself.
public protocol RoutineReferenceReading: Introspector {
    /// One statement for all routines in `scope`. Nil when the account may not
    /// ask. The server names nothing for a routine that is not in the answer,
    /// which does not mean that it uses nothing.
    func namedReferences(in scope: SchemaScope) async throws -> [RoutineID: RoutineUses]?
}

/// An introspector of an engine that tells reading from writing.
public protocol RoutineDetailReading: Introspector {
    /// One statement for each routine. An answer without uses does not mean
    /// that the routine uses nothing.
    ///
    /// - Parameter knowsText: the caller has the text, or knows that the server
    ///   does not give all of it. The answer then need not say the latter,
    ///   where that takes another statement.
    func references(of routine: RoutineID, knowsText: Bool) async throws -> RoutineUses
}
