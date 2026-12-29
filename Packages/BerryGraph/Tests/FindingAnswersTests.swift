import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("Answers to findings")
struct FindingAnswersTests {
    private static let evidence = Evidence(count: .exact, source: .catalog)

    private func finding(_ detail: Finding.Detail, at place: SchemaAnnotation.Place = Annotated.place(), mark: String? = nil) -> Finding {
        Finding(place: place, detail: detail, evidence: Self.evidence, mark: mark)
    }

    private func idle(_ index: String, scans: Int64 = 0, mark: String? = "btree (note)") -> Finding {
        finding(.indexIdle(IndexUse(scans: scans), hasExpression: false), at: Annotated.index(index), mark: mark)
    }

    /// As it is after a person answered `finding`.
    private func answer(
        _ value: String = "For the audit", to finding: Finding, state: SchemaAnnotation.State = .confirmed
    ) -> SchemaAnnotation {
        Annotated.answer(value, to: finding.check, at: finding.place, state: state, seen: AnnotationFacts(finding))
    }

    private func answers(_ entries: SchemaAnnotation..., on engine: SchemaSnapshot.Engine = .postgres) -> FindingAnswers {
        FindingAnswers(entries, engine: engine, collation: nil)
    }

    /// `orders` with these indexes, as it was read last.
    private func orders(_ indexes: [String]) -> SchemaSnapshot {
        let rules = TableRules(indexes: indexes.map { TableRules.Index(name: $0, method: "btree", isUnique: false, parts: [.init("note")]) })
        return Compared.snapshot(.postgres, [Compared.table("orders", [Compared.column("note", "text")], rules: rules)])
    }

    // MARK: Finding the answer

    @Test func theStateOfAnEntrySaysWhatTheAnswerIs() {
        let found = idle("orders_note")
        func status(_ state: String) -> FindingAnswer.Status? {
            answers(answer(to: found, state: .init(rawValue: state))).answer(to: found)?.status
        }
        #expect(status("confirmed") == .answered && status("dismissed") == .setAside && status("suggested") == .suggested)
        // Nothing is known of this one but its words.
        #expect(status("of_a_later_version") == .suggested)
    }

    /// Nobody has said it of the server that the connection leads to now, whose
    /// database has the same names.
    @Test(arguments: [(.confirmed, .answered), (.dismissed, .setAside)] as [(SchemaAnnotation.State, FindingsReport.State)])
    func anAnswerFromAnotherServerIsASuggestion(state: SchemaAnnotation.State, meant: FindingsReport.State) throws {
        let found = key(0.6), shop = try Annotated(.postgres, catalog: "shop", [answer("Test data only", to: found, state: state)])
        func item() throws -> FindingsReport.Item {
            let known = FindingAnswers(try shop.annotations.all(), engine: .postgres, collation: nil)
            return FindingsReport.Item(finding: found, answer: known.answer(to: found))
        }
        func lead(to host: String?) throws {
            var connection = try #require(try shop.store.connectionProfile(id: shop.profile))
            connection.host = host
            try shop.store.save(connection)
        }
        #expect(try item().state == meant)

        try lead(to: "db.example.com")
        let there = try item()
        #expect(there.state == .open && there.answer?.status == .suggested && there.answer?.isFromElsewhere == true)
        #expect(there.answer?.entry.value == "Test data only" && there.answer?.entry.state == state)

        // Saved as it stands, it holds here. Undone, it is what it was before.
        let edit = SchemaAnnotations.Edit(
            place: found.place, field: .finding(found.check), value: "Test data only", former: "Test data only", state: state,
            formerState: state
        )
        let steps = try shop.annotations.confirmReversibly(
            [edit], by: "Binh", seen: [found.place: AnnotationFacts(found)], at: Annotated.later
        ).steps
        #expect(try item().state == meant && item().answer?.isFromElsewhere == false)
        #expect(try steps.count == 1 && shop.annotations.putBack(steps).isEmpty)
        #expect(try item().state == .open && item().answer?.isFromElsewhere == true)

        try lead(to: nil)
        #expect(try item().state == meant)
    }

    /// Of a suggestion nobody knows what it was meant as.
    @Test func aSuggestionFromAnotherServerIsNoAnswerOfAPerson() throws {
        let found = key(0.6), shop = try Annotated(.postgres, catalog: "shop", [answer(to: found, state: .suggested)])
        var connection = try #require(try shop.store.connectionProfile(id: shop.profile))
        connection.host = "db.example.com"
        try shop.store.save(connection)
        let known = FindingAnswers(try shop.annotations.all(), engine: .postgres, collation: nil).answer(to: found)
        #expect(known?.status == .suggested && known?.entry.isFromElsewhere == true && known?.isFromElsewhere == false)
    }

    @Test func anAnswerIsForOneCheckAtOnePlace() {
        let found = idle("orders_note"), entry = answer(to: found)
        let known = answers(entry, Annotated.entry("Orders"))
        #expect(known.answer(to: found)?.entry == entry)
        #expect(known.answer(to: idle("orders_total")) == nil)
        #expect(known.answer(to: finding(.indexBroken(holdsRows: false), at: found.place)) == nil)
        // A column of that name is something else, and so is a name.
        #expect(known.answer(to: finding(.indexBroken(holdsRows: false), at: Annotated.place("orders", "orders_note"))) == nil)
        #expect(answers(Annotated.entry("Orders")).answer(to: finding(.oldTransactionIDs(age: 1))) == nil)
        // SQLite takes the names for one.
        let upper = finding(.indexBroken(holdsRows: false), at: Annotated.index("ORDERS_NOTE", of: "Orders", in: nil))
        let lower = Annotated.answer("x", to: .indexBroken, at: Annotated.index("orders_note", in: nil))
        #expect(answers(lower, on: .sqlite).answer(to: upper)?.entry == lower && answers(lower).answer(to: upper) == nil)
    }

    /// The finding stands at the first table by name.
    @Test func anAnswerAtAnyTableOfACycleIsItsAnswer() {
        let tables = ["accounts", "orders", "people"].map { TableRef(database: "public", name: $0) }
        let found = finding(.referenceCycle(tables), at: Annotated.place("accounts"), mark: "accounts, orders, people")
        let entry = Annotated.answer("By design", to: .referenceCycle, at: Annotated.place("people"))
        let known = answers(entry)
        #expect(known.answer(to: found)?.entry == entry)
        let schema = Compared.snapshot(.postgres, tables.map { Compared.table($0.name, [Compared.column("id")]) })
        #expect(known.withoutFinding(among: [found], ran: [.referenceCycle], in: schema).isEmpty)
        #expect(known.answer(to: finding(.referenceCycle(Array(tables.dropLast())), at: Annotated.place("accounts"))) == nil)
    }

    // MARK: What the answer was given for

    /// A key that has used `share` of its numbers.
    private func key(_ share: Double, type: String = "integer", limit: Decimal = 2_147_483_647) -> Finding {
        finding(
            .keyNearLimit(type: type, last: 1, limit: limit, share: share, isCycling: false), at: Annotated.place("orders", "id"),
            mark: CatalogChecker.mark([type, limit.description])
        )
    }

    private func aged(_ age: Int64) -> Finding { finding(.oldTransactionIDs(age: age)) }

    @Test func aGrowingNumberDoesNotMakeAnAnswerOld() throws {
        let known = answers(answer(to: key(0.52)))
        #expect(known.answer(to: key(0.74))?.isChanged == false && known.answer(to: key(0.99))?.isChanged == false)
        #expect(known.answer(to: key(0.52, limit: 4_294_967_295))?.isChanged == true)
        #expect(answers(answer(to: aged(1_000_000_000))).answer(to: aged(2_000_000_000))?.isChanged == nil)

        // Where only another number can change, nothing is kept.
        let behind = finding(.upkeepBehind(SchemaTableHealth(deadRows: 20_000)))
        #expect(AnnotationFacts(behind) == AnnotationFacts())
        let later = try #require(answers(answer(to: behind)).answer(to: finding(.upkeepBehind(SchemaTableHealth(deadRows: 30_000)))))
        #expect(later.isChanged == nil && later.rise == nil)
    }

    /// As the words say it, which round down.
    @Test func theShareIsAWholeNumber() {
        for (share, percent) in [(0.5, 50), (0.57, 57), (0.7499, 74), (0.75, 75), (0.8999, 89), (0.9, 90), (1, 100)] {
            #expect(key(share).usedPercent == percent, "\(share)")
            let title = FindingWords.title(key(share), in: .english)
            #expect(title.contains("\(percent)%"), "\(title)")
        }
        #expect(aged(1_610_612_735).usedPercent == 74 && aged(1_610_612_736).usedPercent == 75 && aged(.max).usedPercent == 100)
        #expect(idle("orders_note").usedPercent == nil && idle("orders_note").opensAgainAtPercent == nil)
    }

    /// The share of a counter is a quotient of two decimals, which can end
    /// just below the whole number.
    @Test(arguments: 1...100) func theTitleSaysTheNumberThatAnAnswerKeeps(percent: Int) throws {
        let use = SchemaKeyUse(column: "id", type: "integer", last: Decimal(percent * 10), first: 0, limit: 1_000, isCycling: false)
        let finding = key(try #require(use.share))
        #expect(finding.usedPercent == percent)
        let title = FindingWords.title(finding, in: .english)
        #expect(title.contains(" \(percent)%"), "\(title)")
    }

    /// Where `now` stands, with a reason that was given for `then`.
    ///
    /// - Parameter change: makes the entry one that was kept in another way.
    private func back(
        _ then: Finding, _ now: Finding, _ state: SchemaAnnotation.State = .dismissed, change: (inout SchemaAnnotation) -> Void = { _ in }
    ) -> (state: FindingsReport.State, rise: LimitRise?) {
        var entry = answer("Enough for years", to: then, state: state)
        change(&entry)
        let given = answers(entry).answer(to: now)
        #expect(given?.entry.value == "Enough for years")
        return (FindingsReport.Item(finding: now, answer: given).state, given?.rise)
    }

    /// Whoever set it aside had years left then.
    @Test func whatWasSetAsideComesBackAtTheNextStep() {
        for (then, now, rise) in [
            (key(0.52), key(0.7499), nil), (key(0.52), key(0.75), LimitRise(then: 52, now: 75)), (key(0.52), key(0.99), LimitRise(then: 52, now: 99)),
            (key(0.75), key(0.8999), nil), (key(0.8), key(0.9), LimitRise(then: 80, now: 90)), (key(0.9), key(1), nil),
            // A counter that began anew.
            (key(0.9), key(0.52), nil),
            (aged(1_000_000_000), aged(1_600_000_000), nil), (aged(1_000_000_000), aged(1_620_000_000), LimitRise(then: 46, now: 75)),
        ] as [(Finding, Finding, LimitRise?)] {
            let found = back(then, now)
            #expect(found.state == (rise == nil ? .setAside : .open) && found.rise == rise, "\(then.detail) \(now.detail)")
            // It is what the field said when the reason was typed.
            let hasReached = then.opensAgainAtPercent.map { (now.usedPercent ?? 0) >= $0 } ?? false
            #expect(hasReached == (found.state == .open), "\(then.detail) \(now.detail)")
        }
        // An answer is what somebody knows, and says what has changed.
        let answered = back(key(0.52), key(0.91), .confirmed)
        #expect(answered.state == .answered && answered.rise == LimitRise(then: 52, now: 91))
        #expect(back(key(0.52), key(0.99), .suggested).rise == nil)
    }

    /// The reason was given for what is not there any more, and the steps of
    /// the new limit begin at the first one.
    @Test func whatWasSetAsideForAnotherLimitIsOpen() {
        for then in [key(0.52, type: "smallint"), key(0.95, type: "smallint"), key(0.52, limit: 1_000_000), key(0.95, limit: 1_000_000)] {
            for now in [key(0.5), key(0.75), key(0.99)] {
                let found = back(then, now)
                #expect(found.state == .open && found.rise?.isOfAnotherLimit == true, "\(then.detail) \(now.detail)")
                #expect(found.rise?.then == then.usedPercent && found.rise?.now == now.usedPercent)
            }
            #expect(back(then, key(0.99), .confirmed).state == .answered)
        }
    }

    /// Without a mark, as after the schema got another name, or without the
    /// share, as an earlier version kept it.
    @Test func whatWasSetAsideAtAnUnknownShareComesBack() {
        let changes: [(String, (inout SchemaAnnotation) -> Void)] = [
            ("nothing kept", { $0.seen = nil }), ("no mark", { $0.forgetSchema("public") }), ("no share", { $0.seen?.usedPercent = nil }),
        ]
        for (name, change) in changes {
            for then in [key(0.52), key(0.95)] {
                #expect(back(then, key(0.74), change: change).state == .setAside, "\(name)")
                for now in [0.75, 0.99] {
                    let found = back(then, key(now), change: change)
                    #expect(found.state == .open && found.rise == LimitRise(then: nil, now: Int(now * 100)), "\(name)")
                }
            }
        }
        let old = back(aged(1_000_000_000), aged(2_000_000_000)) { $0.seen = nil }
        #expect(old.state == .open && old.rise == LimitRise(then: nil, now: 93))
        // Its limit is always the same, so the share is enough.
        #expect(back(aged(2_000_000_000), aged(2_100_000_000)) { $0.forgetSchema("public") }.state == .setAside)
    }

    /// Or it would come back with every reading.
    @Test func settingItAsideAgainHolds() throws {
        let then = key(0.52, type: "smallint"), now = key(0.91), shop = try Annotated(.postgres, [answer(to: then, state: .dismissed)])
        func state() throws -> FindingsReport.State {
            let given = FindingAnswers(try shop.annotations.all(), engine: .postgres, collation: nil).answer(to: now)
            return FindingsReport.Item(finding: now, answer: given).state
        }
        #expect(try state() == .open)
        let again = Annotated.edit("For the audit", at: now.place, field: .finding(now.check), over: "For the audit", state: .dismissed)
        #expect(try shop.annotations.confirm([again], by: "An", seen: [now.place: AnnotationFacts(now)], at: Annotated.later).isEmpty)
        #expect(try state() == .setAside)
    }

    @Test func whatIsKeptOfADefinitionIsAMark() throws {
        let found = idle("orders_note"), shop = try Annotated()
        let edit = Annotated.edit("For the audit", at: found.place, field: .finding(found.check))
        #expect(try shop.annotations.confirm([edit], by: "An", seen: [found.place: AnnotationFacts(found)], at: Annotated.now).isEmpty)
        let stored = try shop.annotations.all()
        #expect(stored == [answer(to: found)] && stored.first?.seen?.evidence?.count == 16)
        let known = FindingAnswers(stored, engine: .postgres, collation: nil)
        #expect(known.answer(to: found)?.isChanged == false)
        #expect(known.answer(to: idle("orders_note", mark: "btree (note, id)"))?.isChanged == true)
    }

    @Test func answerSurvivesDeletingTheStoredSchema() throws {
        let entry = answer(to: idle("orders_note")), shop = try Annotated(.postgres, [entry])
        try shop.store.updateSchemaGraphState(profileID: shop.profile) { $0.objectCount = 1 }
        try shop.store.deleteSchemaGraph(profileID: shop.profile)
        #expect(try shop.annotations.all() == [entry])
    }

    // MARK: No longer found

    @Test func droppedIndexIsNoLongerFoundAndNotLost() throws {
        let entry = answer(to: idle("orders_note")), other = answer(to: idle("orders_total"))
        let known = answers(entry, other)
        let lost = known.withoutFinding(among: [idle("orders_total")], ran: [.indexIdle], in: orders(["orders_total"]))
        #expect(lost.map { $0.entry } == [entry] && lost.map { $0.candidate } == [nil])
        // So is one that is there and in use again.
        let used = known.withoutFinding(among: [idle("orders_total")], ran: [.indexIdle], in: orders(["orders_note", "orders_total"]))
        #expect(used.map { $0.entry } == [entry])

        let shop = try Annotated(.postgres, [entry])
        #expect(try shop.annotations.unattached(in: orders([])).isEmpty)
        #expect(try shop.annotations.all() == [entry])
    }

    @Test func checkThatDidNotRunLosesNoAnswer() {
        let known = answers(answer(to: idle("orders_note")), Annotated.answer("x", to: .init(rawValue: "later"), at: Annotated.place()))
        #expect(known.withoutFinding(among: [], ran: [.indexBroken], in: orders([])).isEmpty)
        #expect(known.withoutFinding(among: [], ran: [.indexIdle], in: orders([])).map { $0.entry.value } == ["For the audit"])
    }

    /// The sheet for names without a table lists these, or nobody can tell.
    @Test func answersAboutATableThatIsGoneOrUnreadAreNotListed() {
        let known = answers(answer(to: idle("orders_note")), answer(to: finding(.noPrimaryKey(uniqueKey: nil, isEveryColumnNullable: false))))
        func count(in objects: [SchemaSnapshot.Object]) -> Int {
            known.withoutFinding(among: [], ran: [.indexIdle, .noPrimaryKey], in: Compared.snapshot(.postgres, objects)).count
        }
        #expect(count(in: [Compared.table("orders", [Compared.column("id")])]) == 2)
        #expect(count(in: [Compared.table("bills", [Compared.column("id")])]) == 0)
        #expect(count(in: [Compared.table("orders", [], unread: .refused(""))]) == 0)
        #expect(count(in: [Compared.table("orders", [Compared.column("id")], rules: nil)]) == 0)
    }

    @Test func anIndexRenamedElsewhereIsOfferedAndNotTaken() {
        let entry = answer(to: idle("orders_note")), renamed = idle("orders_note_idx")
        func candidates(_ known: FindingAnswers, _ found: [Finding]) -> [Finding?] {
            known.withoutFinding(among: found, ran: [.indexIdle, .indexBroken], in: orders([])).map { $0.candidate }
        }
        #expect(candidates(answers(entry), [renamed]) == [renamed])
        #expect(answers(entry).answer(to: renamed) == nil)

        // Of another definition, another check, or without anything to compare.
        #expect(candidates(answers(entry), [idle("orders_note_idx", mark: "btree (id)")]) == [nil])
        #expect(candidates(answers(entry), [finding(.indexBroken(holdsRows: false), at: renamed.place, mark: renamed.mark)]) == [nil])
        #expect(candidates(answers(answer(to: idle("orders_note", mark: nil))), [idle("orders_note_idx", mark: nil)]) == [nil])
        // Two alike, on either side, say nothing about which is meant.
        #expect(candidates(answers(entry), [renamed, idle("orders_note_new")]) == [nil])
        #expect(candidates(answers(entry, answer(to: idle("orders_remark"))), [renamed]) == [nil, nil])
        // One with an answer of its own needs no other.
        #expect(candidates(answers(entry, answer("Kept", to: renamed)), [renamed]) == [nil])
        // The same index of another table.
        let elsewhere = finding(
            .indexIdle(IndexUse(scans: 0), hasExpression: false), at: Annotated.index("bills_note", of: "bills"), mark: renamed.mark
        )
        #expect(candidates(answers(entry), [elsewhere]) == [nil])
    }
}
