import Foundation

// MARK: - The action table
//
// One table describing every action: what it's called, which tier it belongs to, and what it takes.
// The published JSON Schema is generated from it and so is the validation that runs before an action
// executes, which is the point — a schema maintained beside the check it describes is a schema that
// eventually disagrees with it. `pm api describe` is this table, encoded.

/// What kind of thing an action is, which decides which adapters get to publish it.
public enum ApiTier: String, Codable, CaseIterable {
    /// Changes the project. Published everywhere.
    case mutation
    /// Reads. No side effects. Published everywhere.
    case query
    /// A request to a running app — open a window, reveal a folder. Meaningless headless, so the
    /// stdio and argv adapters list it and refuse it; only the in-process and URL adapters do it.
    case affordance
}

public struct ApiField: Equatable {
    public enum Kind: String, Equatable {
        case string, integer, boolean, taskRef, taskRefList, taskTextList, stringList, any
    }
    public let name: String
    public let kind: Kind
    public let required: Bool
    public let description: String
    public let allowed: [String]?
    /// The smallest value an integer field accepts. Published *and* enforced, like `allowed` and
    /// `required` — an unchecked integer reaches `prefix`/`suffix` and traps the process, which for
    /// `pm mcp` means the server dies mid-session rather than refusing one call.
    public let minimum: Int?

    init(_ name: String, _ kind: Kind, required: Bool = false, _ description: String,
         allowed: [String]? = nil, minimum: Int? = nil) {
        self.name = name
        self.kind = kind
        self.required = required
        self.description = description
        self.allowed = allowed
        self.minimum = minimum
    }
}

public struct ApiActionSpec: Equatable {
    public let name: String
    public let tier: ApiTier
    public let summary: String
    public let fields: [ApiField]
    /// Groups of fields, of each of which exactly one must be given — `task` or `tasks` for the
    /// actions that take either, `due` or `clearDue` for the one that both sets and clears. A plain
    /// `required` list can't say "one of these", and an action that quietly accepted both would have
    /// to invent a rule about which wins. More than one group because `task.setDue` needs two, and an
    /// action that could only express one would have had to leave the second unchecked.
    public let oneOf: [[String]]

    init(name: String, tier: ApiTier, summary: String, fields: [ApiField], oneOf: [[String]] = []) {
        self.name = name
        self.tier = tier
        self.summary = summary
        self.fields = fields
        self.oneOf = oneOf
    }
}

private let tasks = ApiField("tasks", .taskRefList,
                             "Several tasks, acted on in one write. Give this or `task`, not both.")
private let revision = ApiField("revision", .string,
                                "The `revision` from the read this came from. When given, the write "
                                + "happens only if the document is still that one.")

/// The contract version. Clients assert a minimum against this and say "update pm" in one place,
/// rather than each discovering an older binary by having a call fail oddly.
public let apiContractVersion = "1.27.0"

private let project = ApiField("project", .string, required: true,
                               "Project name or unambiguous prefix.")
private let optionalProject = ApiField("project", .string,
                                       "Project name or prefix. Defaults to the focused project.")
private let task = ApiField("task", .taskRef, required: true, "The task to act on.")
private let optionalTask = ApiField("task", .taskRef, "The task to act on. Give this or `tasks`, not both.")

public enum ApiRegistry {
    public static let actions: [ApiActionSpec] = [
        // MARK: Tasks
        ApiActionSpec(name: "task.add", tier: .mutation,
                      summary: "Add a task, to the current session or beside an existing task.",
                      fields: [project,
                               ApiField("text", .string, required: true, "The task's text."),
                               ApiField("due", .string, "Due date, YYYY-MM-DD."),
                               ApiField("anchor", .taskRef, "Insert relative to this task instead of appending to the current session."),
                               ApiField("position", .string, "Where the new task goes relative to the anchor.",
                                        allowed: ["before", "after", "child"]),
                               ApiField("focus", .boolean, "Make the new task the focused one. Default true.")]),
        ApiActionSpec(name: "task.complete", tier: .mutation,
                      summary: "Complete a task, or several, along with their subtrees.",
                      fields: [project, optionalTask, tasks, revision,
                               ApiField("advanceFocus", .boolean, "Move focus onward afterwards. Default true.")],
                      oneOf: [["task", "tasks"]]),
        ApiActionSpec(name: "task.drop", tier: .mutation,
                      summary: "Drop a task, or several, along with their open subtasks: close them without their being done.",
                      fields: [project, optionalTask, tasks, revision,
                               ApiField("advanceFocus", .boolean, "Move focus onward afterwards. Default true.")],
                      oneOf: [["task", "tasks"]]),
        ApiActionSpec(name: "task.reopen", tier: .mutation,
                      summary: "Re-open a completed or dropped task, or several, and put focus back.",
                      fields: [project, optionalTask, tasks, revision],
                      oneOf: [["task", "tasks"]]),
        ApiActionSpec(name: "task.focus", tier: .mutation,
                      summary: "Make this the project's focused task. A task from an older session is picked up into the current one as well, unless pick is false.",
                      fields: [project, task,
                               ApiField("pick", .boolean, "Pick the task up into the current session when it's from an older one. Default true.")]),
        ApiActionSpec(name: "task.pick", tier: .mutation,
                      summary: "Pick up a task from an older session into the current one, or several. The task isn't moved: it stays where it was written, and the current session shows it as picked up.",
                      fields: [project, optionalTask, tasks, revision],
                      oneOf: [["task", "tasks"]]),
        ApiActionSpec(name: "task.release", tier: .mutation,
                      summary: "Put back a picked-up task, or several: take it out of the session it was picked up into. The task itself isn't touched.",
                      fields: [project, optionalTask, tasks, revision,
                               ApiField("session", .string, "The ISO date of the session it was picked up into. Default: its latest pick."),
                               ApiField("sessionOrdinal", .integer, "Which session of that date. Default 0.", minimum: 0),
                               ApiField("sessionDigest", .string, "Digest of that session's label, to catch a session that has since changed.")],
                      oneOf: [["task", "tasks"]]),
        ApiActionSpec(name: "task.keep", tier: .mutation,
                      summary: "Keep a task that has gone stale, or several: say it's still meant without working on it now. Its whole tree counts as touched again; the notes aren't changed and nothing is picked up.",
                      fields: [project, optionalTask, tasks, revision],
                      oneOf: [["task", "tasks"]]),
        ApiActionSpec(name: "task.diveIn", tier: .mutation,
                      summary: "Move focus to the first open leaf under the focused task.",
                      fields: [project]),
        ApiActionSpec(name: "task.setDue", tier: .mutation,
                      summary: "Set or clear the due date on a task, or on several.",
                      fields: [project, optionalTask, tasks, revision,
                               ApiField("due", .string, "Due date, YYYY-MM-DD."),
                               ApiField("clearDue", .boolean, "Remove the due date instead of setting one.")],
                      // Both pairs, because omitting `due` used to mean "clear it" — so a caller that
                      // meant to set a date and left the field out silently lost the one already there.
                      oneOf: [["task", "tasks"], ["due", "clearDue"]]),
        ApiActionSpec(name: "task.setWaiting", tier: .mutation,
                      summary: "Set or clear what a task is waiting on, or do it to several.",
                      fields: [project, optionalTask, tasks, revision,
                               ApiField("waiting", .string,
                                        "What it's waiting on: a project, an area, or a person's name."),
                               ApiField("clearWaiting", .boolean,
                                        "Remove the wait instead of setting one.")],
                      // Both pairs, for the reason `task.setDue` needs both: a caller that meant to
                      // set a target and left the field out would otherwise silently clear the one
                      // already there.
                      oneOf: [["task", "tasks"], ["waiting", "clearWaiting"]]),
        ApiActionSpec(name: "task.setText", tier: .mutation,
                      summary: "Rename a task in place, or several, each to its own new text.",
                      fields: [project, optionalTask, revision,
                               ApiField("text", .string, "The new text, with `task`."),
                               ApiField("tasks", .taskTextList,
                                        "Several tasks to rename in one write, each with its own `text`. "
                                        + "Give this or `task` with `text`, not both.")],
                      oneOf: [["task", "tasks"]]),
        ApiActionSpec(name: "task.wrap", tier: .mutation,
                      summary: "Wrap a task and its subtree in a new parent task.",
                      fields: [project, task,
                               ApiField("text", .string, required: true, "The new parent's text.")]),
        ApiActionSpec(name: "task.unwrap", tier: .mutation,
                      summary: "Dissolve a parent task, promoting its children.",
                      fields: [project, task]),
        ApiActionSpec(name: "task.delete", tier: .mutation,
                      summary: "Delete a task, or several, along with their subtrees.",
                      fields: [project, optionalTask, tasks, revision],
                      oneOf: [["task", "tasks"]]),

        // MARK: Sessions
        ApiActionSpec(name: "session.start", tier: .mutation,
                      summary: "Start a session, unless the current one is still open.",
                      fields: [project, ApiField("label", .string, "Optional label for the session."),
                               ApiField("new", .boolean,
                                        "Start a new session even if the current one is still open. An empty one is still reused."),
                               ApiField("at", .string,
                                        "When the session began, ISO 8601 with a zone, not in the future. Always starts a new session, placed among the others by time.")]),
        ApiActionSpec(name: "session.note", tier: .mutation,
                      summary: "Append a note to the current session, starting one if needed.",
                      fields: [project, ApiField("prose", .string, required: true, "The note.")]),
        ApiActionSpec(name: "session.rename", tier: .mutation,
                      summary: "Change a session's label. Its date is preserved.",
                      fields: [project,
                               ApiField("session", .string, required: true, "Session ISO date or index."),
                               ApiField("sessionOrdinal", .integer, "Which session of that date. Default 0.", minimum: 0),
                               ApiField("sessionDigest", .string, "Digest of the label you read, to catch a session that has since changed."),
                               ApiField("label", .string, required: true, "The new label.")]),
        ApiActionSpec(name: "session.backfillTimes", tier: .mutation,
                      summary: "Give every session whose heading has no start time a best guess: the earliest thing the journal, done log or pick log recorded in it that day, else 9:00 AM.",
                      fields: [project]),
        ApiActionSpec(name: "session.delete", tier: .mutation,
                      summary: "Delete a session that has no tasks in it.",
                      fields: [project,
                               ApiField("session", .string, required: true, "Session ISO date or index."),
                               ApiField("sessionOrdinal", .integer, "Which session of that date. Default 0.", minimum: 0),
                               ApiField("sessionDigest", .string, "Digest of the label you read, to catch a session that has since changed.")]),

        // MARK: Notes
        ApiActionSpec(name: "notes.setDetail", tier: .mutation,
                      summary: "Replace one of the project's detail sections.",
                      fields: [project,
                               ApiField("key", .string, required: true, "Which section.",
                                        allowed: ["title", "summary", "problem", "approach", "goals", "learnings"]),
                               ApiField("value", .any, required: true,
                                        "A string, or an array of strings for goals and learnings.")]),
        ApiActionSpec(name: "notes.addLink", tier: .mutation,
                      summary: "Add a link to the project's links section.",
                      fields: [project,
                               ApiField("text", .string, required: true, "The URL."),
                               ApiField("label", .string, "Link label.")]),

        // MARK: Projects
        ApiActionSpec(name: "project.create", tier: .mutation,
                      summary: "Create a project, numbered within its domain, or an unnumbered area.",
                      fields: [ApiField("title", .string, required: true, "Project or area title."),
                               ApiField("kind", .string, "What to make. Default project.",
                                        allowed: ProjectKind.allCases.map(\.rawValue)),
                               ApiField("domain", .string, "Domain code, e.g. W. Required for a project, refused for an area.")]),
        ApiActionSpec(name: "project.adopt", tier: .mutation,
                      summary: "Take an existing folder in the areas root on as an area, by writing notes into it.",
                      fields: [ApiField("folder", .string, required: true,
                                        "The folder's name, as `project.adoptable` lists it.")]),
        ApiActionSpec(name: "project.rename", tier: .mutation,
                      summary: "Rename a project, keeping its domain and number.",
                      fields: [project, ApiField("title", .string, required: true, "The new title.")]),
        ApiActionSpec(name: "project.archive", tier: .mutation,
                      summary: "Move a project or area to the archive.", fields: [project]),
        ApiActionSpec(name: "project.unarchive", tier: .mutation,
                      summary: "Move a project or area back out of the archive, to wherever its kind lives.",
                      fields: [project]),
        ApiActionSpec(name: "project.setPartOf", tier: .mutation,
                      summary: "Make a project part of a master project, or take it out. One level only.",
                      fields: [project,
                               ApiField("partOf", .string, "The master project or area, by name, code or prefix."),
                               ApiField("clearPartOf", .boolean, "Take the project out of its master instead.")]),
        ApiActionSpec(name: "project.focus", tier: .mutation,
                      summary: "Make this the focused project.", fields: [project]),
        ApiActionSpec(name: "time.count", tier: .mutation,
                      summary: "Answer for a stretch of time: it was this project's, or it wasn't work. Overrides whatever the attention log says about it — fills an away, moves time to another project, or takes it out. A later answer about the same time wins.",
                      fields: [ApiField("from", .string, required: true,
                                        "Where the stretch starts, ISO 8601 with a zone — an away's `from` as `time.aways` gives it."),
                               ApiField("to", .string, required: true,
                                        "Where it ends, exclusive, ISO 8601 with a zone. Not in the future."),
                               ApiField("project", .string,
                                        "The project the time was. Give this or `notWork`, not both."),
                               ApiField("notWork", .boolean,
                                        "The time wasn't work. Give this or `project`, not both."),
                               ApiField("sitting", .boolean,
                                        "Also write it into the project's notes as a session that began at `from`, saying how long was counted and which agent folders were busy. Needs `project`.")],
                      oneOf: [["project", "notWork"]]),

        // MARK: Queries
        ApiActionSpec(name: "project.list", tier: .query,
                      summary: "Every project and area, each with its kind.",
                      fields: [ApiField("scope", .string, "Which folder to list. Default active.",
                                        allowed: ["active", "areas", "archive", "all"]),
                               ApiField("kind", .string, "Only this kind. Default both.",
                                        allowed: ProjectKind.allCases.map(\.rawValue)),
                               ApiField("projects", .stringList,
                                        "Only these projects, by name, prefix or [[link]]. A master brings its members."),
                               ApiField("activity", .boolean,
                                        "Also read each project for what's happening in it: lastActivity (the later of its newest sitting's start and its notes' last write), its newest sitting and what it was about, how many tasks are open, and the soonest due. Sorted newest activity first. Default false.")]),
        ApiActionSpec(name: "project.adoptable", tier: .query,
                      summary: "Folders in the areas root that could become areas but haven't yet.",
                      fields: []),
        ApiActionSpec(name: "project.get", tier: .query,
                      summary: "One project's paths and domain, its master and its members.", fields: [project]),
        // MARK: Cards
        //
        // The board enters the contract at 1.20.0 (docs/items.md D9). Two actions, not a surface: what
        // a project *holds* and how to put something in it, which is the half of a board that means
        // anything away from a window. Where a card sits, how big it is and what is tiled stay the
        // app's — they are answers to questions only a board can ask.
        ApiActionSpec(name: "card.add", tier: .mutation,
                      summary: "Put an item on a project's board: a web card for an address, a document in the project's docs folder for anything else. It goes in the named frame, or in the project's Inbox.",
                      fields: [optionalProject,
                               ApiField("text", .string, required: true,
                                        "An address, which makes a web card, or text, which becomes a document named after its first line."),
                               ApiField("frame", .string,
                                        "The frame to add it to, by label. Made if the board hasn't got one. Defaults to Inbox.")]),
        ApiActionSpec(name: "card.list", tier: .query,
                      summary: "What a project's board holds: every item, grouped by the frame it sits in.",
                      fields: [optionalProject,
                               ApiField("sort", .string, "How the items are ordered within each frame.",
                                        allowed: CanvasItemSort.allCases.map(\.rawValue)),
                               ApiField("frame", .string, "One frame's items, by label, rather than the whole board.")]),
        ApiActionSpec(name: "notes.get", tier: .query,
                      summary: "A project's notes, tasks, and focused task.", fields: [project]),
        ApiActionSpec(name: "task.list", tier: .query,
                      summary: "A project's tasks, each with the reference needed to act on it.",
                      fields: [optionalProject,
                               ApiField("includeCompleted", .boolean, "Include completed and dropped tasks. Default false."),
                               ApiField("limit", .integer, "Cap the number returned.", minimum: 0)]),
        ApiActionSpec(name: "task.whatsDue", tier: .query,
                      summary: "Open tasks with a due date, soonest first.",
                      fields: [optionalProject, ApiField("limit", .integer, "Cap the number returned.", minimum: 0)]),
        ApiActionSpec(name: "task.progress", tier: .query,
                      summary: "How many of a project's tasks are done. Dropped tasks are left out of the total.", fields: [optionalProject]),
        ApiActionSpec(name: "focus.get", tier: .query,
                      summary: "The focused project and its focused task.", fields: []),
        ApiActionSpec(name: "config.get", tier: .query, summary: "The pm configuration.", fields: []),
        ApiActionSpec(name: "config.set", tier: .mutation,
                      summary: "Set one configuration key.",
                      fields: [ApiField("key", .string, required: true, "Configuration key."),
                               ApiField("value", .any, required: true, "The new value.")]),

        ApiActionSpec(name: "task.search", tier: .query,
                      summary: "Find open tasks across every project by the words in them.",
                      fields: [ApiField("query", .string, required: true, "Words to look for, in any order."),
                               ApiField("project", .string, "Break ties toward this project. Defaults to the focused one."),
                               ApiField("scope", .string, "Which projects to search. Default all.",
                                        allowed: ["active", "archive", "all"]),
                               ApiField("projects", .stringList,
                                        "Only these projects' tasks, by name, prefix or [[link]]. A master brings its members. Default every project."),
                               ApiField("limit", .integer, "How many to return. Default 20.", minimum: 0)]),
        ApiActionSpec(name: "task.waiting", tier: .query,
                      summary: "Everything you're waiting on, grouped by what it's waiting on.",
                      fields: [ApiField("scope", .string, "Which projects to look in. Default active.",
                                        allowed: ["active", "archive", "all"]),
                               ApiField("projects", .stringList,
                                        "Only these projects' tasks, by name, prefix or [[link]]. A master brings its members. What they wait on can be anywhere. Default every project.")]),
        ApiActionSpec(name: "task.done", tier: .query,
                      summary: "What got done: tasks completed in a period, across every project, newest first.",
                      fields: [ApiField("period", .string, "Which span. Default today.",
                                        allowed: ["today", "week"]),
                               ApiField("since", .string, "First day to include, YYYY-MM-DD. Overrides the period's start."),
                               ApiField("until", .string, "Last day to include, YYYY-MM-DD. Overrides the period's end."),
                               ApiField("scope", .string, "Which projects to look in. Default all.",
                                        allowed: ["active", "archive", "all"]),
                               ApiField("includeDropped", .boolean, "Also list tasks dropped in the period, marked. Default false.")]),
        ApiActionSpec(name: "time.spent", tier: .query,
                      summary: "Where the time went: how long each project had your attention in a period, longest first, and what came of it. A span is measured when Folio recorded it, inferred when it didn't, and counted when someone answered for it with time.count; the report marks inferred and counted time.",
                      fields: [ApiField("period", .string, "Which span. Default today.",
                                        allowed: ["today", "yesterday", "week"]),
                               ApiField("since", .string, "First day to include, YYYY-MM-DD. Overrides the period's start."),
                               ApiField("until", .string, "Last day to include, YYYY-MM-DD. Overrides the period's end."),
                               ApiField("projects", .stringList,
                                        "Only these projects, by name, prefix or [[link]]. A master brings its members. Default every project.")]),
        ApiActionSpec(name: "time.aways", tier: .query,
                      summary: "The stretches nobody touched the machine that are still open questions: from a pause, lock or sleep to the next time attention landed, 10 min to 4 h, not quiet focus and not yet answered with time.count. Oldest first, each with the project it interrupted.",
                      fields: [ApiField("period", .string, "Which span. Default today.",
                                        allowed: ["today", "yesterday", "week"]),
                               ApiField("since", .string, "First day to include, YYYY-MM-DD. Overrides the period's start."),
                               ApiField("until", .string, "Last day to include, YYYY-MM-DD. Overrides the period's end."),
                               ApiField("projects", .stringList,
                                        "Only aways that interrupted these projects, by name, prefix or [[link]]. A master brings its members. Default every project.")]),
        ApiActionSpec(name: "session.list", tier: .query,
                      summary: "The sittings in a period, across projects, in the order the day went: each with its prose, the tasks written and picked up in it, what was finished or dropped while it was going on, and when it ended (endedAt, its last sign of life). Completions that fell in no sitting are listed apart, as elsewhere.",
                      fields: [ApiField("period", .string, "Which span. Default today.",
                                        allowed: ["today", "yesterday", "week"]),
                               ApiField("since", .string, "First day to include, YYYY-MM-DD. Overrides the period's start."),
                               ApiField("until", .string, "Last day to include, YYYY-MM-DD. Overrides the period's end."),
                               ApiField("projects", .stringList,
                                        "Only these projects, by name, prefix or [[link]]. A master brings its members. Default every project."),
                               ApiField("time", .boolean, "Also say how long each sitting ran, from the attention log, let its attention move endedAt later, and mark a sitting no attention was on as kind capture or agent. Default false.")]),
        ApiActionSpec(name: "task.due", tier: .query,
                      summary: "Open tasks due by a date, across projects, soonest first and overdue first of all. A line is listed when it says a date itself, not when it inherits one.",
                      fields: [ApiField("until", .string,
                                        "How far ahead: today, week (the next seven days, the default), or through a day given as YYYY-MM-DD."),
                               ApiField("projects", .stringList,
                                        "Only these projects, by name, prefix or [[link]]. A master brings its members. Default every active project and area.")]),
        ApiActionSpec(name: "task.leftovers", tier: .query,
                      summary: "Open tasks left in older sittings, across projects: grouped by project and then by sitting, oldest first, each sitting with what it was about and each task with its last pick-up.",
                      fields: [ApiField("before", .string,
                                        "How old a sitting has to be: before today (the default), before yesterday, before this week, or before a day given as YYYY-MM-DD."),
                               ApiField("projects", .stringList,
                                        "Only these projects, by name, prefix or [[link]]. A master brings its members. Default every active project and area.")]),
        ApiActionSpec(name: "capture.parse", tier: .query,
                      summary: "Read a typed capture line: its text, its due date, and the project it names.",
                      fields: [ApiField("text", .string, required: true,
                                        "A line as somebody would type it, e.g. \"Email Dana due:friday @redesign\"."),
                               ApiField("now", .string, "Today's date, YYYY-MM-DD. Defaults to today.")]),

        // MARK: Journal
        ApiActionSpec(name: "journal.list", tier: .query,
                      summary: "Recent writes made through the contract, newest first.",
                      fields: [ApiField("project", .string, "Only this project's writes."),
                               ApiField("limit", .integer, "How many entries. Default 50.", minimum: 0)]),
        ApiActionSpec(name: "journal.undo", tier: .mutation,
                      summary: "Reverse a write, if the file is still exactly as that write left it.",
                      fields: [ApiField("entry", .string, "Which entry, from journal.list. Default the most recent reversible one."),
                               ApiField("project", .string, "Only consider this project's writes.")]),

        // MARK: Affordances — listed so the boundary is documented, refused by the headless adapters.
        ApiActionSpec(name: "app.openWindow", tier: .affordance,
                      summary: "Open the project's window in Folio.", fields: [optionalProject]),
        ApiActionSpec(name: "app.openInFinder", tier: .affordance,
                      summary: "Reveal the project's folder in Finder.", fields: [optionalProject]),
        ApiActionSpec(name: "app.openInObsidian", tier: .affordance,
                      summary: "Open the project's notes in Obsidian.", fields: [optionalProject]),
        ApiActionSpec(name: "app.showPanel", tier: .affordance,
                      summary: "Show Folio's focus panel.", fields: []),
        ApiActionSpec(name: "app.settings", tier: .affordance,
                      summary: "Open Folio's settings.", fields: []),
        ApiActionSpec(name: "app.openPageAsNewCard", tier: .affordance,
                      summary: "Put the page open in the front window's web card on its board as a new card, where it is.",
                      fields: []),
    ]

    public static func spec(_ name: String) -> ApiActionSpec? {
        actions.first { $0.name == name }
    }
}

// MARK: - Schema

extension ApiField {
    /// This field as JSON Schema. The one description of the field's shape, used to publish and to
    /// validate.
    var schema: JSONValue {
        var out: [String: JSONValue] = ["description": .string(description)]
        switch kind {
        case .string: out["type"] = .string("string")
        case .integer: out["type"] = .string("integer")
        case .boolean: out["type"] = .string("boolean")
        case .any: break  // a string, a number, or an array of strings, depending on the key
        case .stringList:
            out["type"] = .string("array")
            out["items"] = .object(["type": .string("string")])
        case .taskRefList:
            out["type"] = .string("array")
            out["items"] = ApiField("item", .taskRef, description).schema
        case .taskTextList:
            out["type"] = .string("array")
            var item = ApiField("item", .taskRef, description).schema.objectValue ?? [:]
            var properties = item["properties"]?.objectValue ?? [:]
            properties["text"] = .object(["type": .string("string"), "description": .string("This task's new text.")])
            item["properties"] = .object(properties)
            item["required"] = .array([.string("line"), .string("text")])
            out["items"] = .object(item)
        case .taskRef:
            out["type"] = .string("object")
            out["required"] = .array([.string("line")])
            out["properties"] = .object([
                "session": .object([
                    "type": .string("string"),
                    "description": .string("The session's ISO date (preferred) or its index."),
                ]),
                "sessionOrdinal": .object([
                    "type": .string("integer"),
                    "minimum": .number(0),
                    "description": .string("Which session of that date, when a project has more than one. Default 0."),
                ]),
                "line": .object([
                    "type": .string("integer"),
                    "minimum": .number(0),
                    "description": .string("The task's ordinal among the task lines of its session."),
                ]),
                "digest": .object([
                    "type": .string("string"),
                    "description": .string("The task's digest, from a read. Proves the reference still names the task you saw."),
                ]),
            ])
        }
        if let allowed { out["enum"] = .array(allowed.map { .string($0) }) }
        if let minimum { out["minimum"] = .number(Double(minimum)) }
        return .object(out)
    }
}

extension ApiActionSpec {
    public var inputSchema: JSONValue {
        var properties: [String: JSONValue] = [:]
        for field in fields { properties[field.name] = field.schema }
        var out: [String: JSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
        ]
        let required = fields.filter(\.required).map { JSONValue.string($0.name) }
        if !required.isEmpty { out["required"] = .array(required) }
        if !oneOf.isEmpty {
            out["allOf"] = .array(oneOf.map { group in
                .object(["oneOf": .array(group.map { .object(["required": .array([.string($0)])]) })])
            })
        }
        return .object(out)
    }

    var manifestEntry: JSONValue {
        .object([
            "name": .string(name),
            "tier": .string(tier.rawValue),
            "summary": .string(summary),
            "input": inputSchema,
        ])
    }
}

/// The manifest: what a client generates its tool list, its flags, or its typed client from.
///
/// `tiers` names which of them an adapter should publish. A headless adapter takes mutation and
/// query and leaves affordances alone; the panel takes all three.
public func apiManifest() -> JSONValue {
    .object([
        "contractVersion": .string(apiContractVersion),
        "tiers": .object([
            "mutation": .string("Changes the project. Every adapter publishes these."),
            "query": .string("Reads, with no side effects. Every adapter publishes these."),
            "affordance": .string("Requests to a running app. Only the in-process and URL adapters can perform these."),
        ]),
        "actions": .array(ApiRegistry.actions.map(\.manifestEntry)),
    ])
}
