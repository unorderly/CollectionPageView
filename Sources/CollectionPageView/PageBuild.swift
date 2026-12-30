import QuartzCore
import SwiftUI

/// Lets a page build in steps, so that it never blocks the app for long. A page that comes into view starts with what
/// it shows first, and the pager grants the steps for everything else while it's idle.
@MainActor @Observable
public final class PageBuild {
    /// Observed on its own, so that a step only updates the views it builds.
    @MainActor @Observable
    fileprivate final class Step {
        var isBuilt = false
    }

    /// Whether the page came into view, so that it has to show what fits on screen.
    public private(set) var isRevealed = false
    /// Whether the page is in view, and not only kept for the next swipe.
    public private(set) var isInView = false
    /// Whether every step is built. From then on, new content shows right away, unless it's a `part`.
    private var hasAllSteps = false {
        didSet { self.skipsSteps = self.hasAllSteps }
    }

    public var isComplete: Bool {
        self.hasAllSteps && self.parts.allSatisfy(\.build.isComplete)
    }

    /// The height the page is built for.
    @ObservationIgnored public internal(set) var pageHeight: CGFloat {
        didSet { self.parts.forEach { $0.build.pageHeight = self.pageHeight } }
    }

    @ObservationIgnored private var animationEnd: CFTimeInterval = 0
    /// Called when a page that was complete needs more steps.
    @ObservationIgnored var onNeedsSteps: (() -> Void)?

    /// `hasAllSteps`, for views that must not update once it changes.
    @ObservationIgnored private var skipsSteps = false
    @ObservationIgnored private var steps: [Step] = []
    @ObservationIgnored private var grantedSteps = 0
    @ObservationIgnored private var neededSteps = 0
    @ObservationIgnored private var neededOffscreenSteps = 0
    @ObservationIgnored private var parts: [(name: String, id: AnyHashable, build: PageBuild)] = []

    init(pageHeight: CGFloat) {
        self.pageHeight = pageHeight
    }

    /// Whether the content of a step shows. Views that read this update once it does.
    public func isBuilt(step: Int) -> Bool {
        if self.skipsSteps {
            return true
        }
        while self.steps.count <= step {
            let new = Step()
            new.isBuilt = self.steps.count < self.grantedSteps
            self.steps.append(new)
        }
        return self.steps[step].isBuilt
    }

    /// A part of the page with steps of its own, e.g. a column. Parts follow the page's own steps in the order they joined.
    /// A part can join a complete page, and builds anew once it gets another `id`.
    public func part(_ name: String, id: AnyHashable) -> PageBuild {
        let index = self.parts.firstIndex { $0.name == name }
        if let index, self.parts[index].id == id {
            return self.parts[index].build
        }
        let build = PageBuild(pageHeight: self.pageHeight)
        build.isRevealed = self.isRevealed
        build.isInView = self.isInView
        build.onNeedsSteps = { [weak self] in self?.onNeedsSteps?() }
        if let index {
            self.parts[index] = (name, id, build)
        } else {
            self.parts.append((name, id, build))
        }
        return build
    }

    public func removePart(_ name: String) {
        self.parts.removeAll { $0.name == name }
    }

    /// Reports the steps the page needs in total, and those it needs while it's out of view.
    public func needs(steps: Int, offscreen: Int) {
        self.neededSteps = steps
        self.neededOffscreenSteps = offscreen
        if self.needsStep(isSelected: true) {
            self.onNeedsSteps?()
        }
    }

    /// Holds back the steps while the page animates, which building anything would disturb.
    public func animates(for duration: TimeInterval) {
        self.animationEnd = CACurrentMediaTime() + duration
    }

    var isAnimating: Bool {
        CACurrentMediaTime() < self.animationEnd
    }

    /// Builds everything that is left at once.
    public func finish() {
        self.finishOwnSteps()
        self.parts.forEach { $0.build.finish() }
    }

    private func finishOwnSteps() {
        guard !self.hasAllSteps else { return }
        self.withoutAnimation {
            self.hasAllSteps = true
            for step in self.steps where !step.isBuilt {
                step.isBuilt = true
            }
        }
    }

    /// Whether the page holds more than it needs while it's out of view.
    var exceedsOffscreenNeeds: Bool {
        (self.neededOffscreenSteps < self.neededSteps && (self.hasAllSteps || self.grantedSteps > self.neededOffscreenSteps))
            || self.parts.contains(where: \.build.exceedsOffscreenNeeds)
    }

    func needsStep(isSelected: Bool) -> Bool {
        self.needsOwnStep(isSelected: isSelected) || self.parts.contains { $0.build.needsStep(isSelected: isSelected) }
    }

    private func needsOwnStep(isSelected: Bool) -> Bool {
        !self.hasAllSteps && self.grantedSteps < (isSelected ? self.neededSteps : self.neededOffscreenSteps)
    }

    func grantStep(isSelected: Bool) {
        guard self.needsOwnStep(isSelected: isSelected) else {
            self.parts.first { $0.build.needsStep(isSelected: isSelected) }?.build.grantStep(isSelected: isSelected)
            return
        }
        self.grantedSteps += 1
        self.withoutAnimation {
            if self.steps.count >= self.grantedSteps {
                self.steps[self.grantedSteps - 1].isBuilt = true
            }
        }
        if self.grantedSteps >= self.neededSteps {
            self.finishOwnSteps()
        }
    }

    func reveal() {
        self.withoutAnimation {
            self.isRevealed = true
            self.isInView = true
        }
        self.parts.forEach { $0.build.reveal() }
    }

    func leaveView() {
        self.withoutAnimation {
            self.isInView = false
        }
        self.parts.forEach { $0.build.leaveView() }
    }

    /// Building content isn't a change to it, so it shows without its insertion transition.
    private func withoutAnimation(_ changes: () -> Void) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, changes)
    }
}

extension EnvironmentValues {
    /// Set on the pages of a `PageView`.
    @Entry public var pageBuild: PageBuild?
}
