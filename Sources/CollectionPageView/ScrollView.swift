import Combine
import LogMacro
import UIKit

protocol PageCell: UIView {
    var build: PageBuild { get }
    /// The pager's `preparationKey` that the page was last visible or built with.
    var preparationKey: AnyHashable? { get set }
}

class ScrollPageView<Cell: PageCell, Value: Hashable>:
    UIScrollView, UIScrollViewDelegate
    where Value: Comparable, Value: Strideable, Value.Stride == Int, Value: CustomStringConvertible {
    let publisher: CurrentValueSubject<Value, Never>

    private var selected: Value {
        didSet {
            if oldValue != self.selected {
                self.preparesBackwards = self.selected < oldValue
                DispatchQueue.main.async {
                    self.publisher.send(self.selected)
                }
            }
        }
    }

    var configureCell: (Cell, Value) -> Void

    /// Builds the pages next to the selected one while this returns `true` and the pager is idle, so that a swipe
    /// doesn't start with building the page it reveals.
    var canPrepareNeighbors: (() -> Bool)?
    /// Pages that are out of view are built again when this changes, instead of catching up once a swipe reveals them.
    var preparationKey: AnyHashable? {
        didSet {
            if self.preparationKey != oldValue {
                self.scheduleBuild()
            }
        }
    }

    /// Built pages that aren't visible. They wait outside the view hierarchy, where they don't lay out.
    private var preparedCells: [Value: Cell] = [:]
    private var buildTimer: Timer?
    private var preparesBackwards = false
    /// Off after the kept pages had to go, until the next swipe or until the app comes back.
    private var keepsNeighbors = true
    /// Whether the attached page had its last step and only finishes its layout.
    private var isSettling = false

    private static var stepDelay: TimeInterval { 1 / 60 }
    private static var idleDelay: TimeInterval { 0.3 }

    private func isNeighbor(_ value: Value) -> Bool {
        abs(self.selected.distance(to: value)) <= 1
    }

    private var attachedPreparedCell: Cell? {
        self.preparedCells.values.first { $0.superview != nil }
    }

    private func scheduleBuild(after delay: TimeInterval? = nil) {
        self.buildTimer?.invalidate()
        guard self.window != nil else { return }
        let timer = Timer(timeInterval: delay ?? Self.idleDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.buildNextStep() }
        }
        self.buildTimer = timer
        // The default mode pauses while the user scrolls. An attached page that is out of view leaves then, so that it
        // doesn't react to what happens to the selected one.
        RunLoop.main.add(timer, forMode: self.attachedPreparedCell != nil ? .common : .default)
    }

    /// Takes one step at a time, so that touches are handled in between.
    private func buildNextStep() {
        let isIdle = self.bounds.width > 0 && !self.hasActiveScroll && self.nextValue == nil
            && RunLoop.current.currentMode != .tracking
            && (self.views[self.selected] as? Cell)?.build.isAnimating != true
        let canPrepare = isIdle && self.canPrepareNeighbors?() == true

        if let cell = self.attachedPreparedCell {
            if canPrepare, cell.build.needsStep(isSelected: false) {
                self.isSettling = false
                cell.build.grantStep(isSelected: false)
                self.scheduleBuild(after: Self.stepDelay)
            } else if canPrepare, !self.isSettling {
                self.isSettling = true
                self.scheduleBuild()
            } else {
                cell.removeFromSuperview()
                self.scheduleBuild()
            }
            return
        }
        guard isIdle else {
            self.scheduleBuild()
            return
        }

        if let cell = self.views[self.selected] as? Cell, !cell.build.isComplete {
            if cell.build.needsStep(isSelected: true) {
                cell.build.grantStep(isSelected: true)
            } else {
                cell.build.finish()
            }
            self.scheduleBuild(after: Self.stepDelay)
            return
        }
        guard self.canPrepareNeighbors != nil, self.keepsNeighbors else { return }
        guard canPrepare else {
            self.scheduleBuild()
            return
        }

        let neighbors = [self.preparesBackwards ? -1 : 1, self.preparesBackwards ? 1 : -1].map(self.selected.advanced(by:))
        if let stale = self.preparedCells.first(where: {
            !self.isNeighbor($0.key) || $0.value.preparationKey != self.preparationKey || $0.value.build.exceedsOffscreenNeeds
        }) {
            self.preparedCells[stale.key] = nil
            self.scheduleBuild(after: Self.stepDelay)
        } else if self.views.contains(where: { $0.value is Cell && !self.isViewVisible(for: $0.key) }) {
            // Left behind by a swipe that returned to the selected page.
            self.updateViews()
        } else if let value = neighbors.first(where: { self.preparedCells[$0]?.build.needsStep(isSelected: false) ?? true }) {
            let cell = self.makeCell(for: value)
            self.preparedCells[value] = cell
            // A kept page still has the frame it had when it was in view.
            cell.frame = CGRect(origin: self.offset(for: value), size: self.bounds.size)
            // Stays until it had all its steps.
            self.isSettling = false
            self.addSubview(cell)
            self.scheduleBuild(after: Self.stepDelay)
        }
    }

    private func makeCell(for value: Value) -> Cell {
        if let prepared = self.preparedCells.removeValue(forKey: value) {
            return prepared
        }
        let cell = Cell(frame: .zero)
        cell.frame = CGRect(origin: self.offset(for: value), size: self.bounds.size)
        cell.preparationKey = self.preparationKey
        self.configure(cell, for: value)
        return cell
    }

    private func configure(_ cell: Cell, for value: Value) {
        self.configureCell(cell, value)
        cell.build.onNeedsSteps = { [weak self] in
            guard let self, self.buildTimer?.isValid != true else { return }
            self.scheduleBuild()
        }
    }

    private func makeVisibleCell(for value: Value) -> Cell {
        let cell = self.makeCell(for: value)
        cell.build.reveal()
        return cell
    }

    /// Pages that are out of view only save time, so they're the first to go when memory is short.
    @objc private func discardPreparedCells() {
        self.removePreparedCells()
        self.keepsNeighbors = false
    }

    private func removePreparedCells() {
        self.preparedCells.values.forEach { $0.removeFromSuperview() }
        self.preparedCells = [:]
    }

    @objc private func resumeBuilding() {
        self.keepsNeighbors = true
        self.scheduleBuild(after: 1)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        self.scheduleBuild(after: 1)
    }

    func updateCells(_ update: (Cell, Value) -> Void) {
        for (value, cell) in self.preparedCells {
            update(cell, value)
        }
        for (value, view) in self.views {
            if let cell = view as? Cell {
                update(cell, value)
            }
        }
    }

    private var pages: [Value] = []
    private var nextValue: Value?
    private var bufferSize = 2
    private var views: [Value: UIView] = [:]
    private var centerPage: Value

    private func updatePages() {
        if let next = self.nextValue, next != self.centerPage {
            if self.centerPage > next {
                self.pages = Array(next.advanced(by: -self.bufferSize + 1)...next)
                    + Array(self.centerPage...self.centerPage.advanced(by: self.bufferSize))
            } else {
                self.pages = Array(self.centerPage.advanced(by: -self.bufferSize)...self.centerPage)
                    + Array(next...next.advanced(by: self.bufferSize - 1))
            }
        } else {
            self.pages = Array(self.centerPage.advanced(by: -self.bufferSize)...self.centerPage.advanced(by: self.bufferSize))
        }
    }

    init(selected: Value,
         configureCell: @escaping (Cell, Value) -> Void) {
        self.configureCell = configureCell
        self.publisher = CurrentValueSubject(selected)
        self.selected = selected
        self.centerPage = selected
        super.init(frame: .zero)
        self.showsHorizontalScrollIndicator = false
        self.showsVerticalScrollIndicator = false
        self.scrollsToTop = false
        self.isPagingEnabled = true
        // Pages are laid out and paged by the bounds width, and cells inset themselves for the safe area, so
        // horizontal safe area insets (e.g. a vertical bar or the status column on the iPhone Duo) must not
        // shift the content and misalign the pages.
        self.contentInsetAdjustmentBehavior = .never
        self.backgroundColor = .clear
        self.delegate = self
        if #available(iOS 26.0, *) {
            self.topEdgeEffect.isHidden = true
        }
        self.updatePages()

        for name in [UIApplication.didReceiveMemoryWarningNotification, UIApplication.didEnterBackgroundNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(self.discardPreparedCells), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(self.resumeBuilding),
                                               name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    var animator: UIViewPropertyAnimator?
    func select(value: Value) {
        if value != self.nextValue, self.selected != value || self.nextValue != nil {
            guard self.bounds.width > 0 else {
                self.selected = value
                return
            }

            self.nextValue = value

            DispatchQueue.main.async {
                self.publisher.send(value)
            }

            if let animator, animator.isRunning {
                animator.stopAnimation(true)
            }

            self.updatePages()
            self.updateViews()

            let animator = UIViewPropertyAnimator(duration: 0.3, curve: .easeInOut)
            animator.addAnimations {
                self.setContentOffset(self.offset(for: value), animated: false)
            }
            animator.addCompletion { _ in
                self.updateSelection(force: true)
                self.ensurePaging()
                self.recenter(force: true)
            }
            animator.startAnimation()
            self.animator = animator
        }
    }

    func createPlaceholderView() -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        return view
    }

    func updateViews() {
        // Its place can belong to another page now. It gets its remaining steps once the pager is idle again.
        self.attachedPreparedCell?.removeFromSuperview()

        var (reusableCells, reusablePlaceholders) = self.views.filter { !self.pages.contains($0.key) }.values
            .compactMapSplit { $0 as? Cell }

        var updated: [Value: UIView] = [:]
        for value in self.pages {
            if let existing = self.views[value] {
                if !self.isViewVisible(for: value), let cell = existing as? Cell {
                    let new: UIView
                    if let reused = reusablePlaceholders.popLast() {
                        new = reused
                    } else {
                        new = self.createPlaceholderView()
                        self.addSubview(new)
                    }
                    updated[value] = new
                    if self.canPrepareNeighbors != nil, self.isNeighbor(value) {
                        cell.removeFromSuperview()
                        cell.build.leaveView()
                        cell.preparationKey = self.preparationKey
                        self.preparedCells[value] = cell
                    } else {
                        reusableCells.append(cell)
                    }
                } else {
                    updated[value] = existing
                }
            } else {
                if self.isViewVisible(for: value) {
                    let new: Cell
                    if self.preparedCells[value] == nil, let reused = reusableCells.popLast() {
                        new = reused
                        self.configure(new, for: value)
                        new.build.reveal()
                    } else {
                        new = self.makeVisibleCell(for: value)
                        self.addSubview(new)
                    }
                    updated[value] = new
                } else {
                    let new: UIView
                    if let reused = reusablePlaceholders.popLast() {
                        new = reused
                    } else {
                        new = self.createPlaceholderView()
                        self.addSubview(new)
                    }
                    updated[value] = new
                }
            }
        }

        for reusableCell in reusableCells {
            reusableCell.removeFromSuperview()
        }

        for reusablePlaceholder in reusablePlaceholders {
            reusablePlaceholder.removeFromSuperview()
        }

        self.views = updated
        self.keepsNeighbors = true
        self.scheduleBuild()

        self.forceRelayout = true
        self.setNeedsLayout()
    }

    func isViewVisible(for value: Value) -> Bool {
        if value == self.selected || value == self.nextValue {
            return true
        } else {
            let offset = self.offset(for: value).x
            let threshold: CGFloat = min(2, self.bounds.width)
            let viewBounds = (self.contentOffset.x + threshold)..<(self.contentOffset.x + self.bounds.width - threshold)
            return viewBounds.overlaps(offset..<offset + self.bounds.width)
        }
    }

    func index(for value: Value) -> Int {
        self.pages.firstIndex(of: value) ?? 0
    }

    func offset(for value: Value) -> CGPoint {
        let index = self.index(for: value)
        return CGPoint(x: self.bounds.width * CGFloat(index), y: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var oldSize = CGSize.zero
    var forceRelayout = false

    var hasActiveScroll: Bool {
        if #available(iOS 17.4, *), self.isScrollAnimating {
            true
        } else {
            self.isDragging || self.isTracking || self.isDecelerating
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        var contentOffset: CGFloat = self.contentOffset.x
        if self.oldSize != self.bounds.size || self.forceRelayout {
            self.forceRelayout = false
            if self.views.isEmpty, self.bounds.width > 0 {
                // Pages build once they have a size, instead of a first time for an empty one.
                self.centerPage = self.selected
                self.updatePages()
                self.contentOffset = self.offset(for: self.selected)
                self.updateViews()
            }
            if self.oldSize != self.bounds.size {
                self.removePreparedCells()
                self.scheduleBuild()
            }
            var oldOffset = self.contentOffset.x

            // UIScrollView rounds the contentOffset sometimes, which can lead to `isViewVisible` reporting wrong views because of rounding errors when the view is resizing.
            // We fix this, by using the real contentOffset of the visible page, incase we are not currently animating.
            let oldSelectedOffset = self.oldSize.width * CGFloat(self.index(for: self.selected))
            if abs(oldOffset - oldSelectedOffset) < 1, !self.hasActiveScroll {
                oldOffset = oldSelectedOffset
            }

            self.contentSize = CGSize(width: self.bounds.width * CGFloat(self.views.count),
                                      height: self.bounds.height)

            for (index, value) in self.pages.enumerated() {
                let offset = CGPoint(x: self.bounds.width * CGFloat(index),
                                     y: 0)
                self.views[value]?.frame = CGRect(origin: offset, size: self.bounds.size)
            }

            if self.oldSize.width <= 0 || (!self.hasActiveScroll && self.nextValue == nil) {
                // At rest the selected page is the only valid position. Snapping to it also recovers from offsets
                // UIKit adjusted while the bounds changed, e.g. when the iPhone Duo switches displays.
                contentOffset = self.offset(for: self.selected).x
            } else {
                contentOffset = oldOffset / self.oldSize.width * self.bounds.width
            }
            self.contentOffset.x = contentOffset
            self.oldSize = self.bounds.size
        }

        self.updateSelection()
        self.recenter()
        self.checkVisible()

        if self.traitCollection.layoutDirection == .rightToLeft {
            self.transform = CGAffineTransform(rotationAngle: CGFloat(Double.pi))
            self.subviews.forEach { $0.transform = CGAffineTransform(rotationAngle: CGFloat(Double.pi)) }
        }
    }

    func checkVisible() {
        for value in self.pages {
            if self.isViewVisible(for: value), let oldView = self.views[value], !(oldView is Cell) {
                let cell = self.makeVisibleCell(for: value)
                cell.frame = oldView.frame
                oldView.removeFromSuperview()
                self.addSubview(cell)
                self.views[value] = cell
            }
        }
    }

    func updateSelection(force: Bool = false) {
        guard self.bounds.width > 0 else {
            self.nextValue = nil
            return
        }

        let offset = self.offset(for: self.selected).x

        guard force
            || self.contentOffset.x <= offset - self.bounds.width
            || self.contentOffset.x >= offset + self.bounds.width
        else {
            return
        }

        let index = Int(round(self.contentOffset.x / self.bounds.width))

        if self.pages.indices ~= index {
            if self.nextValue == nil || self.nextValue == self.pages[index] {
                self.nextValue = nil
                self.selected = self.pages[index]
            }
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if self.isDecelerating {
            self.recenter(force: true)
        }
        self.nextValue = nil
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        self.updateSelection(force: true)
        self.ensurePaging()
        self.recenter(force: true)
    }

    func ensurePaging() {
        let selectedOffset = self.offset(for: self.selected).x

        if abs(self.contentOffset.x - selectedOffset) > 1 {
            self.contentOffset.x = selectedOffset
        }
    }

    func recenter(force: Bool = false) {
        guard self.bounds.width > 0 else {
            return
        }

        let centerOffset = self.offset(for: self.centerPage)
        let selectedOffset = self.offset(for: self.selected)

        if (!self.isDecelerating && abs(centerOffset.x - selectedOffset.x) / self.bounds.width >= CGFloat(self.bufferSize))
            || (force && self.centerPage != self.selected) {
            self.centerPage = self.selected
            self.updatePages()

            let newOffset = self.offset(for: self.selected)
            self.contentOffset.x = self.contentOffset.x + (newOffset.x - selectedOffset.x)
            self.updateViews()
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer.view is ScrollPageView,
           gestureRecognizer == self.panGestureRecognizer,
           gestureRecognizer.numberOfTouches == 3 {
            return false
        }

        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

extension Collection {
    func compactMapSplit<ElementOfResult>(_ transform: (Element) throws -> ElementOfResult?) rethrows -> ([ElementOfResult], [Element]) {
        var filtered = [ElementOfResult]()
        var rest = [Element]()
        for element in self {
            if let new = try transform(element) {
                filtered.append(new)
            } else {
                rest.append(element)
            }
        }
        return (filtered, rest)
    }
}
