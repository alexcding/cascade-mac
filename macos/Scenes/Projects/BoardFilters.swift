import AppKit

/// The board's own filters in the Dashboard's tag style: a JQL clause, applied on Return, and
/// whose cards to show.
final class BoardFilters: NSStackView {
    private let board: WebBoardViewModel
    private let query = IconField(symbol: "line.3.horizontal.decrease", size: 10, weight: .bold, placeholder: String(localized: "Filter, e.g. component = iOS"),
                                  font: 12.5, height: 30, lit: .wash(0.5), idle: Theme.palette.buttonBorder.nsColor)
    private lazy var assignee = MenuTag(.outlined, identifier: "project-board-assignee") { [weak self] in self?.people() ?? [] }
    private var observing: Observing?

    init(board: WebBoardViewModel) {
        self.board = board
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 8
        query.widthAnchor.constraint(equalToConstant: 240).isActive = true
        query.toolTip = String(localized: "A JQL clause ANDed into the board (blank = everything). Return applies.")
        query.field.typed = { board.queryDraft = $0 }
        query.field.submitted = { board.applyQuery() }
        query.editing = { board.queryEditing = $0 }
        [query, assignee].forEach(addArrangedSubview)
        observing = Observing { [weak self] in self?.update() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    private func update() {
        query.show(board.queryDraft)
        let title = switch board.assigneeFilter {
        case "": String(localized: "All assignees")
        case WebBoardViewModel.unassigned: String(localized: "Unassigned")
        case let id: board.assignees.first { $0.id == id }?.name ?? String(localized: "All assignees")
        }
        assignee.show(title, active: !board.assigneeFilter.isEmpty)
    }
    private func people() -> [NSMenuItem] {
        let board = board, picked = board.assigneeFilter
        let choices = [("", String(localized: "All assignees"))] + (board.showsUnassignedFilter ? [(WebBoardViewModel.unassigned, String(localized: "Unassigned"))] : [])
            + board.assignees.map { ($0.id, $0.name) }
        return choices.map { id, name in MenuCommand(name, on: id == picked) { board.setAssigneeFilter(id) } }
    }
}
