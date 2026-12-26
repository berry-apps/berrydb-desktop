import BerryCore
import BerryStore
import SwiftUI

/// The plans that the one in front can be compared with.
struct PlanCompareMenu: View {
    let shown: ComparedPlan
    let library: PlanLibrary
    /// The tab's own result, which is not offered.
    var shownID: EditorResult.ID?
    @State private var request: PlanComparisonRequest?
    /// Read when the plan appears and when the pointer comes near, since a
    /// menu that is open does not change.
    @State private var saves: [SavedPlanRecord] = []

    /// The newest ones; the window of saved plans has them all.
    private static let mostSaves = 12

    var body: some View {
        let others = saves.filter { save in
            if case .saved(let record) = shown.place { record.id != save.id } else { true }
        }
        let open = library.openPlans().filter { $0.id != shownID && $0.plan.engine.driver == shown.plan.engine.driver }
        // With no room for the words the menu shows its symbol.
        ViewThatFits(in: .horizontal) {
            menu(others, open).labelStyle(.titleAndIcon)
            menu(others, open).labelStyle(.iconOnly)
        }
        .controlSize(.small)
        .help(L("Compare this plan with another one, step by step"))
        .onAppear(perform: look)
        .onHover { if $0 { look() } }
        .onChange(of: shown.plan.statement) { look() }
        .sheet(item: $request) { PlanComparisonView(request: $0, library: library) }
    }

    private func menu(_ others: [SavedPlanRecord], _ open: [(id: EditorResult.ID, title: String, plan: KeptPlan)]) -> some View {
        Menu {
            Section(L("Saved Plans of This Query")) {
                if others.isEmpty { Text(L("None saved yet")) }
                ForEach(others.prefix(Self.mostSaves)) { record in
                    let title = PlanComparisonText().save(record, hasDatabases: shown.plan.engine.driver.hasDatabases)
                    Button(title) { compare(.saved(record)) { () throws(KeptPlan.Problem) in try library.load(record) } }
                }
            }
            if !open.isEmpty {
                Section(L("Plans in Open Tabs")) {
                    ForEach(open, id: \.id) { item in
                        Button(item.title) { compare(.tab(item.title)) { ComparedPlan(plan: item.plan, place: .tab(item.title)) } }
                    }
                }
            }
            Divider()
            Button(L("Plan File…")) {
                guard let file = PlanLibrary.chooseFile() else { return }
                compare(.file(file.lastPathComponent)) { () throws(KeptPlan.Problem) in try PlanLibrary.open(file) }
            }
        } label: {
            Label(L("Compare With"), systemImage: "square.split.2x1")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func look() { saves = library.saves(of: shown.plan) }

    private func compare(_ place: ComparedPlan.Place, _ load: () throws(KeptPlan.Problem) -> ComparedPlan) {
        request = PlanComparisonRequest(shown: shown, other: Result(catching: load), otherPlace: place)
    }
}
