import Foundation

/// A question the app offers on a screen, for somebody who does not know what
/// to ask there.
enum PreparedQuestion: String, CaseIterable, Sendable {
    // About one finding of the insights, and about all of them.
    case findingMeaning, findingCheck, findingFix, firstFinding, findingsSummary
    // About a table in the graph explorer, and about all of them.
    case tableChange, tableOrder, tableRole, schemaSubject, tableGroups
    // About one recorded change, and about the history as a whole.
    case changeNote, changeRisk, changePurpose, historySummary, historyPeak
    // About a step of a plan, and about the plan.
    case stepSlow, stepFaster, planExplained, planFaster
    // About one session, and about all of them.
    case sessionBlockers, sessionWork, sessionEnd, rootBlocker, serverWork, serverAttention

    /// On the screen, and in the conversation in place of the whole text.
    var title: String {
        switch self {
        case .findingMeaning: L("What does this finding mean?")
        case .findingCheck: L("What should I check before I act on it?")
        case .findingFix: L("How do I fix it?")
        case .firstFinding: L("Which finding should I look at first?")
        case .findingsSummary: L("Summarise these findings")
        case .tableChange: L("What breaks if I change it?")
        case .tableOrder: L("How do I change it safely?")
        case .tableRole: L("What is it for?")
        case .schemaSubject: L("What is this database about?")
        case .tableGroups: L("Which tables belong together?")
        case .changeNote: L("Summarise these changes for a release note")
        case .changeRisk: L("Which of these changes can break queries?")
        case .changePurpose: L("What were these changes for?")
        case .historySummary: L("How has this schema changed?")
        case .historyPeak: L("When did it change most?")
        case .stepSlow: L("Why is this step slow?")
        case .stepFaster: L("What would make this step faster?")
        case .planExplained: L("Explain this plan in plain words")
        case .planFaster: L("What would make this statement faster?")
        case .sessionBlockers: L("Who holds up this session?")
        case .sessionWork: L("What is this session doing?")
        case .sessionEnd: L("Is it safe to end this session?")
        case .rootBlocker: L("Which session holds up the others?")
        case .serverWork: L("What is the server busy with?")
        case .serverAttention: L("Does anything here need attention?")
        }
    }

    /// What the assistant is asked, in English like the facts. No two are the
    /// same: the conversation keeps the text and finds the title by it.
    var request: String {
        switch self {
        case .findingMeaning: "Explain the selected finding: what it means for this database, and how much it matters."
        case .findingCheck: "Say what to check before acting on the selected finding, and what can go wrong."
        case .findingFix: "Say how to fix the selected finding step by step, with the statements where they can be told from what is here."
        case .firstFinding: "Say which of these findings to look at first, in what order, and why."
        case .findingsSummary: "Summarise these findings for a colleague who does not see the screen."
        case .tableChange: "Say what can break when the selected table or view is changed: the tables and views that depend on it and the recent queries that use it."
        case .tableOrder: "Say how to change the selected table or view safely, and in which order to look at the tables and views that depend on it."
        case .tableRole: "Say what the selected table or view is probably for, judging by its name and by what it is connected to. Say that this is a guess."
        case .schemaSubject: "Say what this database is probably about, judging by the names of its tables. Say that this is a guess."
        case .tableGroups: "Group these tables by the subject they are about."
        case .changeNote: "Summarise the selected change of the schema for a release note: short, and for readers who know the product but not the database."
        case .changeRisk: "Say which parts of the selected change can break existing queries or programs, and how."
        case .changePurpose: "Say what the selected change was probably for. Say that this is a guess."
        case .historySummary: "Summarise how the schema changed over time, judging by the numbers of the recorded changes."
        case .historyPeak: "Say when the schema changed most, and what kind of changes these were."
        case .stepSlow: "Explain why the selected step takes as much as it does, compared with the rest of the plan. If it is not slow, say so."
        case .stepFaster: "Say what would make the selected step faster, such as an index, another condition or newer statistics, and what each of these costs."
        case .planExplained: "Explain in plain words, and in the order it happens, what this plan does. The reader has not read a plan before."
        case .planFaster: "Say what would make the statement of this plan faster, the most useful first, and what each of these costs."
        case .sessionBlockers: "Say which session holds up the selected one, why, and what would let it go on."
        case .sessionWork: "Explain what the selected session is doing, and whether anything about it is unusual."
        case .sessionEnd: "Say what happens when the selected session is ended: what is undone, who can go on, and what to check first."
        case .rootBlocker: "Say which session is at the root of the waiting, whom it holds up, and what would let them go on."
        case .serverWork: "Summarise what the server is busy with."
        case .serverAttention: "Say whether anything in this list needs attention, and why."
        }
    }
}
