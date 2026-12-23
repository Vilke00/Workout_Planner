import Foundation
import Observation
import UIKit

/// Runs the active workout: set order, rest timer, alerts, control notification and saving the log.
@Observable
final class WorkoutManager {
    static let shared = WorkoutManager()

    enum Field { case reps, weight, minutes, meters }

    private(set) var session: WorkoutSession?
    var isPresented = false

    @ObservationIgnored private var ticker: Timer?

    private init() {
        session = Persistence.load(WorkoutSession.self, from: "session.json")
        // A workout started before the update: tell time and distance exercises apart.
        if var s = session {
            for i in s.exercises.indices {
                let sets = s.exercises[i].sets
                s.exercises[i].mode = s.exercises[i].mode.resolved(minutes: sets.map(\.minutes), meters: sets.map(\.meters))
            }
            session = s
        }
    }

    var isActive: Bool { session != nil }

    // MARK: Lifecycle

    /// Called on app launch: continue a workout that was running when the app was closed.
    func restoreIfNeeded() {
        guard session != nil else { return }
        if let end = session?.restEndDate, end <= Date() {
            session?.restEndDate = nil
            persist()
        }
        startTicker()
        if AppSettings.keepAlive { AlertSoundPlayer.shared.startKeepAlive() }
        if let s = session {
            LiveActivityController.shared.restore(routineName: s.routineName,
                                                  startDate: s.startDate,
                                                  state: activityState(s))
        }
        updateControlNotification()
    }

    func start(plan: Plan, routine: Routine, restBetweenExercises: Int) {
        let store = AppStore.shared
        let exercises: [SessionExercise] = routine.exercises.map { item in
            let info = store.exercise(item.exerciseID)
            return SessionExercise(
                routineExerciseID: item.id,
                target: item.target.isEmpty ? nil : item.target,
                exerciseID: item.exerciseID,
                name: info?.name ?? "Exercise",
                primaryMuscles: info?.primaryMuscles ?? [],
                secondaryMuscles: info?.secondaryMuscles ?? [],
                mode: item.mode,
                restSeconds: item.restSeconds,
                supersetWithNext: item.supersetWithNext,
                sets: item.sets.map { SessionSet(reps: $0.reps, weight: $0.weight, minutes: $0.minutes, meters: $0.meters) }
            )
        }
        let steps = WorkoutSession.buildSteps(exercises: exercises, restBetweenExercises: restBetweenExercises)
        guard !exercises.isEmpty, !steps.isEmpty else { return }

        session = WorkoutSession(planID: plan.id,
                                 routineID: routine.id,
                                 planName: plan.name,
                                 routineName: routine.name,
                                 startDate: Date(),
                                 restBetweenExercises: restBetweenExercises,
                                 exercises: exercises,
                                 steps: steps)
        persist()
        startTicker()
        NotificationManager.shared.requestAuthorization()
        if AppSettings.keepAlive { AlertSoundPlayer.shared.startKeepAlive() }
        if let s = session {
            LiveActivityController.shared.start(routineName: s.routineName,
                                                startDate: s.startDate,
                                                state: activityState(s))
        }
        updateControlNotification()
        isPresented = true
    }

    /// Saves completed sets to history and ends the workout.
    func finish() {
        guard let s = session else { return }
        let logged: [LoggedExercise] = s.exercises.compactMap { ex in
            let done = ex.sets.filter { $0.status == .done }
            guard !done.isEmpty else { return nil }
            return LoggedExercise(exerciseID: ex.exerciseID,
                                  name: ex.name,
                                  mode: ex.mode,
                                  sets: done.map { LoggedSet(reps: $0.reps, weight: $0.weight, minutes: $0.minutes, meters: $0.meters) },
                                  primaryMuscles: ex.primaryMuscles,
                                  secondaryMuscles: ex.secondaryMuscles)
        }
        if !logged.isEmpty {
            let log = WorkoutLog(date: s.startDate,
                                 duration: Date().timeIntervalSince(s.startDate),
                                 planName: s.planName,
                                 routineName: s.routineName,
                                 exercises: logged)
            AppStore.shared.addLog(log)
        }
        end()
    }

    func discard() { end() }

    private func end() {
        ticker?.invalidate()
        ticker = nil
        session = nil
        isPresented = false
        Persistence.remove("session.json")
        NotificationManager.shared.clearAll()
        AlertSoundPlayer.shared.stopKeepAlive()
        LiveActivityController.shared.endAll()
    }

    func openFromNotification() {
        if session != nil { isPresented = true }
    }

    // MARK: Sets

    func completeCurrentSet() {
        guard var s = session, let step = s.currentStep else { return }
        s.exercises[step.exerciseIndex].sets[step.setIndex].status = .done
        s.advance()
        let rest = s.isFinished ? 0 : step.restAfter
        if rest > 0 {
            s.restEndDate = Date().addingTimeInterval(TimeInterval(rest))
            s.restDuration = rest
        } else {
            s.restEndDate = nil
            s.restDuration = 0
        }
        session = s
        afterChange(restChanged: true)
    }

    func skipCurrentSet() {
        guard var s = session, let step = s.currentStep else { return }
        s.exercises[step.exerciseIndex].sets[step.setIndex].status = .skipped
        s.advance()
        session = s
        afterChange(restChanged: false)
    }

    /// Changes a value of a set (the current one when indexes are nil).
    func adjust(_ field: Field, by delta: Double, exerciseIndex: Int? = nil, setIndex: Int? = nil) {
        guard var s = session else { return }
        let e: Int
        let i: Int
        if let exerciseIndex, let setIndex {
            e = exerciseIndex
            i = setIndex
        } else if let step = s.currentStep {
            e = step.exerciseIndex
            i = step.setIndex
        } else {
            return
        }
        guard s.exercises.indices.contains(e), s.exercises[e].sets.indices.contains(i) else { return }
        var set = s.exercises[e].sets[i]
        switch field {
        case .reps: set.reps = max(0, set.reps + Int(delta))
        case .weight: set.weight = max(0, set.weight + delta)
        case .minutes: set.minutes = max(0, set.minutes + delta)
        case .meters: set.meters = max(0, set.meters + delta)
        }
        s.exercises[e].sets[i] = set
        session = s
        persist()
        updateControlNotification()
    }

    /// "10x62.5" -> 10 reps, 62.5 kg. Time: "1.5x20" -> 1.5 min, 20 kg. Distance: "30x40" -> 30 m, 40 kg.
    func applyQuickEdit(_ text: String) {
        guard var s = session, let step = s.currentStep else { return }
        let numbers = Fmt.numbers(in: text)
        guard !numbers.isEmpty else { return }
        var set = s.exercises[step.exerciseIndex].sets[step.setIndex]
        switch s.exercises[step.exerciseIndex].mode {
        case .weightReps:
            set.reps = Int(min(numbers[0], 10_000).rounded())
        case .time:
            set.minutes = min(numbers[0], 10_000)
        case .distance:
            set.meters = min(numbers[0], 1_000_000)
        }
        if numbers.count > 1 { set.weight = min(numbers[1], 10_000) }
        s.exercises[step.exerciseIndex].sets[step.setIndex] = set
        session = s
        persist()
        updateControlNotification()
    }

    /// Makes the first pending set of an exercise current. Returns false if it has none.
    @discardableResult
    func jump(toExercise exerciseIndex: Int) -> Bool {
        guard var s = session else { return false }
        guard let index = s.steps.indices.first(where: {
            s.steps[$0].exerciseIndex == exerciseIndex && s.isPending(s.steps[$0])
        }) else { return false }
        s.stepIndex = index
        session = s
        persist()
        updateControlNotification()
        return true
    }

    @discardableResult
    func jump(toExercise exerciseIndex: Int, set setIndex: Int) -> Bool {
        guard var s = session else { return false }
        guard let index = s.steps.indices.first(where: {
            s.steps[$0].exerciseIndex == exerciseIndex && s.steps[$0].setIndex == setIndex && s.isPending(s.steps[$0])
        }) else { return false }
        s.stepIndex = index
        session = s
        persist()
        updateControlNotification()
        return true
    }

    /// Sets a value typed by hand (e.g. 200 kg) on any set, also on sets already done.
    func setValue(_ field: Field, to value: Double, exerciseIndex e: Int, setIndex i: Int) {
        guard var s = session,
              s.exercises.indices.contains(e),
              s.exercises[e].sets.indices.contains(i) else { return }
        let v = value.isFinite ? max(0, value) : 0
        var set = s.exercises[e].sets[i]
        switch field {
        case .reps: set.reps = Int(min(v, 10_000).rounded())
        case .weight: set.weight = min(v, 10_000)
        case .minutes: set.minutes = min(v, 10_000)
        case .meters: set.meters = min(v, 1_000_000)
        }
        guard set != s.exercises[e].sets[i] else { return }
        s.exercises[e].sets[i] = set
        session = s
        persist()
        updateControlNotification()
    }

    /// Fixes a set entered by mistake: mark a done set as not done / skipped, or a skipped one as done.
    func setStatus(_ status: SetStatus, exerciseIndex e: Int, setIndex i: Int) {
        guard var s = session,
              s.exercises.indices.contains(e),
              s.exercises[e].sets.indices.contains(i) else { return }
        s.exercises[e].sets[i].status = status
        if s.isFinished {
            // Everything was done and a set was reopened: make it the current one.
            s.advance()
        } else if let step = s.currentStep, !s.isPending(step) {
            s.advance()
        }
        session = s
        persist()
        updateControlNotification()
    }

    // MARK: Rest timer

    func adjustRest(by seconds: Int) {
        guard var s = session, let end = s.restEndDate else { return }
        let newEnd = end.addingTimeInterval(TimeInterval(seconds))
        if newEnd <= Date() {
            s.restEndDate = nil
        } else {
            s.restEndDate = newEnd
            s.restDuration = max(1, s.restDuration + seconds)
        }
        session = s
        afterChange(restChanged: true)
    }

    func skipRest() {
        guard session?.restEndDate != nil else { return }
        session?.restEndDate = nil
        afterChange(restChanged: true)
    }

    /// Starts a rest manually (tap on the timer while it isn't running).
    func startRestNow() {
        guard var s = session else { return }
        var seconds = 60
        if let step = s.currentStep {
            let exerciseRest = s.exercises[step.exerciseIndex].restSeconds
            if exerciseRest > 0 { seconds = exerciseRest }
        }
        s.restEndDate = Date().addingTimeInterval(TimeInterval(seconds))
        s.restDuration = seconds
        session = s
        afterChange(restChanged: true)
    }

    // MARK: Lock screen controls

    /// From the Live Activity +/− buttons. value 0 = reps / minutes / meters, 1 = kg.
    func adjustFromControls(value: Int, direction: Int) {
        guard let s = session, let step = s.currentStep else { return }
        let sign = direction < 0 ? -1.0 : 1.0
        switch (s.exercises[step.exerciseIndex].mode, value) {
        case (.weightReps, 0): adjust(.reps, by: sign)
        case (.time, 0): adjust(.minutes, by: sign * 0.5)
        case (.distance, 0):
            let meters = s.exercises[step.exerciseIndex].sets[step.setIndex].meters
            adjust(.meters, by: Self.meterStep(from: meters, up: sign > 0))
        default: adjust(.weight, by: sign * AppSettings.weightStep)
        }
    }

    /// Carries move in steps of 5 m, longer distances (over 100 m) in steps of 50 m.
    static func meterStep(from meters: Double, up: Bool) -> Double {
        if up { return meters < 100 ? 5 : 50 }
        return meters <= 100 ? -5 : -50
    }

    private func category(for mode: TrackingMode) -> NotificationManager.Category {
        switch mode {
        case .weightReps: return .weight
        case .time: return .time
        case .distance: return .distance
        }
    }

    func handleNotificationAction(_ id: String, text: String?) {
        guard let s = session else { return }
        switch id {
        case NotificationManager.Action.done.rawValue:
            completeCurrentSet()
        case NotificationManager.Action.skip.rawValue:
            skipCurrentSet()
        case NotificationManager.Action.minus.rawValue:
            if let step = s.currentStep, s.exercises[step.exerciseIndex].mode == .weightReps {
                adjust(.reps, by: -1)
            }
        case NotificationManager.Action.edit.rawValue:
            if let text { applyQuickEdit(text) }
        default:
            break
        }
    }

    // MARK: Internals

    private func afterChange(restChanged: Bool) {
        persist()
        if restChanged {
            NotificationManager.shared.clearRestEnd()
            if let end = session?.restEndDate {
                let content = restEndContent()
                // Scheduled slightly late; if the app is awake it cancels this and beeps itself.
                NotificationManager.shared.scheduleRestEnd(at: end.addingTimeInterval(1.5),
                                                           title: content.title,
                                                           body: content.body,
                                                           category: content.category)
            }
        }
        updateControlNotification()
    }

    private func persist() {
        if let session {
            Persistence.save(session, to: "session.json")
        } else {
            Persistence.remove("session.json")
        }
    }

    private func startTicker() {
        ticker?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func tick() {
        if AppSettings.keepAlive { AlertSoundPlayer.shared.ensureRunning() }
        guard let end = session?.restEndDate, Date() >= end else { return }
        restFinished()
    }

    private func restFinished() {
        session?.restEndDate = nil
        persist()
        NotificationManager.shared.cancelPendingRestEnd()
        let beeped = AlertSoundPlayer.shared.playRestEnd(sound: AppSettings.restSound, vibrate: AppSettings.restVibrate)
        // The ticker runs on the main run loop.
        let appActive = MainActor.assumeIsolated { UIApplication.shared.applicationState == .active }
        let backupSound = AppSettings.restSound && (!appActive || !beeped)
        let content = restEndContent()
        NotificationManager.shared.showRestEndNow(title: content.title, body: content.body,
                                                  category: content.category, withSound: backupSound)
        updateControlNotification()
    }

    private func restEndContent() -> (title: String, body: String, category: NotificationManager.Category?) {
        guard let s = session, let step = s.currentStep else {
            return ("Rest is over", "Time for the next set.", nil)
        }
        let ex = s.exercises[step.exerciseIndex]
        let set = ex.sets[step.setIndex]
        var body = "Next: \(ex.name) · Set \(step.setIndex + 1)/\(ex.sets.count) · \(Fmt.setValue(set, mode: ex.mode))"
        if let target = targetText(ex) { body += " · target \(target)" }
        let category = self.category(for: ex.mode)
        return ("Rest is over", body, category)
    }

    private func activityState(_ s: WorkoutSession) -> WorkoutActivityAttributes.ContentState {
        var restStart: Date? = nil
        if let end = s.restEndDate {
            restStart = end.addingTimeInterval(-TimeInterval(max(s.restDuration, 1)))
        }
        guard let step = s.currentStep else {
            return WorkoutActivityAttributes.ContentState(exerciseName: s.routineName,
                                                          setNumber: 0, setCount: 0, isTime: false,
                                                          firstValue: "", secondValue: "",
                                                          restStart: nil, restEnd: nil, finished: true,
                                                          target: nil)
        }
        let ex = s.exercises[step.exerciseIndex]
        let set = ex.sets[step.setIndex]
        let first: String
        switch ex.mode {
        case .weightReps: first = String(set.reps)
        case .time: first = Fmt.num(set.minutes)
        case .distance: first = Fmt.num(set.meters)
        }
        return WorkoutActivityAttributes.ContentState(exerciseName: ex.name,
                                                      setNumber: step.setIndex + 1,
                                                      setCount: ex.sets.count,
                                                      isTime: ex.mode == .time,
                                                      isDistance: ex.mode == .distance,
                                                      firstValue: first,
                                                      secondValue: Fmt.num(set.weight),
                                                      restStart: restStart,
                                                      restEnd: s.restEndDate,
                                                      finished: false,
                                                      target: targetText(ex))
    }

    /// "8–12 reps" / "AMRAP" for weight exercises with a target.
    private func targetText(_ ex: SessionExercise) -> String? {
        guard ex.mode == .weightReps else { return nil }
        return ex.target?.text
    }

    /// Live Activity when it runs (normal install), otherwise the control notification (LiveContainer).
    private func updateControlNotification() {
        guard let s = session else {
            NotificationManager.shared.removeControl()
            return
        }
        if LiveActivityController.shared.isRunning {
            LiveActivityController.shared.update(activityState(s))
            NotificationManager.shared.removeControl()
            return
        }
        guard let step = s.currentStep else {
            NotificationManager.shared.postControl(title: "All sets done 💪",
                                                   subtitle: s.routineName,
                                                   body: "Open the app and tap Finish to save the workout.",
                                                   category: nil)
            return
        }
        let ex = s.exercises[step.exerciseIndex]
        let set = ex.sets[step.setIndex]
        var subtitle = "Set \(step.setIndex + 1)/\(ex.sets.count) · \(Fmt.setValue(set, mode: ex.mode))"
        if let target = targetText(ex) { subtitle += " · target \(target)" }
        let category = self.category(for: ex.mode)
        var body = "Started \(Fmt.time(s.startDate))"
        if let end = s.restEndDate {
            body = "Rest until \(Fmt.time(end)) · " + body
        }
        NotificationManager.shared.postControl(title: ex.name,
                                               subtitle: subtitle,
                                               body: body,
                                               category: category)
    }
}
