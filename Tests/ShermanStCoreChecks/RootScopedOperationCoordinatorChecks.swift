import Foundation
import ShermanStCore

func runRootScopedOperationCoordinatorChecks() async -> Int {
    var passed = 0
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if condition { passed += 1 } else { failures.append(name) }
    }

    let coordinator = RootScopedOperationCoordinator()
    let invalidHome = OperationRootKey.home(
        identity: FileObjectIdentity(deviceNumber: 1, fileNumber: 0, creationTimeNanoseconds: 1)
    )
    let home = OperationRootKey.home(
        identity: FileObjectIdentity(deviceNumber: 1, fileNumber: 100, creationTimeNanoseconds: 10)
    )
    let firstVolume = OperationRootKey.mountedVolume(generation: UUID())
    let secondVolume = OperationRootKey.mountedVolume(generation: UUID())

    check(!(await coordinator.registerRoot(invalidHome)), "invalid home-root identity cannot register a lane")
    check(await coordinator.registerRoot(home), "validated home root registers")
    check(await coordinator.registerRoot(firstVolume), "first mounted generation registers")
    check(await coordinator.registerRoot(secondVolume), "second mounted generation registers")
    check(!(await coordinator.registerRoot(firstVolume)), "same root key cannot be registered twice")

    check(!(await coordinator.enqueue(operationID: "unknown-root-op", on: .mountedVolume(generation: UUID()))), "unknown root cannot accept queued work")
    check(!(await coordinator.enqueue(operationID: "", on: home)), "empty operation ID is rejected")
    check(await coordinator.enqueue(operationID: "volume-one-1", on: firstVolume), "first volume operation enqueues")
    check(await coordinator.enqueue(operationID: "volume-one-2", on: firstVolume), "second volume operation enqueues behind first")
    check(await coordinator.enqueue(operationID: "volume-two-1", on: secondVolume), "second volume lane accepts independent work")
    check(await coordinator.enqueue(operationID: "volume-two-2", on: secondVolume), "second volume lane preserves its own queue")
    check(await coordinator.enqueue(operationID: "home-1", on: home), "home-root operation enqueues independently")
    check(await coordinator.enqueue(operationID: "home-2", on: home), "home-root queue preserves FIFO order")
    check(!(await coordinator.enqueue(operationID: "volume-one-1", on: secondVolume)), "duplicate outstanding operation ID is rejected across roots")

    check(await coordinator.startNext(on: firstVolume) == "volume-one-1", "first volume lane starts its FIFO head")
    check(await coordinator.startNext(on: firstVolume) == nil, "one running operation blocks a second start on the same lane")
    check(await coordinator.startNext(on: secondVolume) == "volume-two-1", "second volume progresses concurrently")
    check(await coordinator.startNext(on: home) == "home-1", "home root progresses independently")

    let firstVolumeTask = Task<Void, Never> {
        do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch {}
    }
    let secondVolumeTask = Task<Void, Never> {
        do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch {}
    }
    let homeTask = Task<Void, Never> {
        do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch {}
    }
    check(await coordinator.attachRunningTask(firstVolumeTask, operationID: "volume-one-1"), "first volume running task attaches")
    check(await coordinator.attachRunningTask(secondVolumeTask, operationID: "volume-two-1"), "second volume running task attaches")
    check(await coordinator.attachRunningTask(homeTask, operationID: "home-1"), "home running task attaches")

    let firstQuiesce = await coordinator.quiesce(firstVolume)
    check(firstQuiesce?.cancelledQueuedOperationIDs == ["volume-one-2"] &&
          firstQuiesce?.runningOperationID == "volume-one-1" &&
          firstQuiesce?.runningTaskCancellationSignalled == true,
          "quiescing one volume cancels only its queued work and signals its running task")
    check(firstVolumeTask.isCancelled && !secondVolumeTask.isCancelled && !homeTask.isCancelled,
          "volume quiesce does not cancel another volume or home-root task")
    let firstSnapshot = await coordinator.snapshot(for: firstVolume)
    let secondSnapshot = await coordinator.snapshot(for: secondVolume)
    let homeSnapshot = await coordinator.snapshot(for: home)
    check(firstSnapshot?.state == .quiescing && firstSnapshot?.queuedOperationIDs.isEmpty == true &&
          firstSnapshot?.runningOperationID == "volume-one-1" && firstSnapshot?.runningTaskCancellationRequested == true,
          "quiescing lane closes admission and retains running work until acknowledged")
    check(secondSnapshot?.state == .active && secondSnapshot?.queuedOperationIDs == ["volume-two-2"] &&
          homeSnapshot?.state == .active && homeSnapshot?.queuedOperationIDs == ["home-2"],
          "unaffected volume and home lanes preserve their queues")
    let quiescingEnqueueAccepted = await coordinator.enqueue(operationID: "volume-one-3", on: firstVolume)
    let quiescingStart = await coordinator.startNext(on: firstVolume)
    check(!quiescingEnqueueAccepted && quiescingStart == nil,
          "quiescing lane rejects new work and cannot start queued work")

    await firstVolumeTask.value
    check(await coordinator.finishOperation(operationID: "volume-one-1"), "cancelled running operation finishes only after task acknowledgement")
    check(!(await coordinator.finishOperation(operationID: "volume-one-1")), "finished operation cannot finish twice")

    secondVolumeTask.cancel()
    homeTask.cancel()
    await secondVolumeTask.value
    await homeTask.value
    check(await coordinator.finishOperation(operationID: "volume-two-1"), "unaffected volume operation completes")
    check(await coordinator.finishOperation(operationID: "home-1"), "home operation completes independently")
    let nextSecondVolumeOperation = await coordinator.startNext(on: secondVolume)
    let nextHomeOperation = await coordinator.startNext(on: home)
    check(nextSecondVolumeOperation == "volume-two-2" && nextHomeOperation == "home-2",
          "unaffected lanes continue their own FIFO queues")

    let secondVolumeTask2 = Task<Void, Never> {
        do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch {}
    }
    check(await coordinator.attachRunningTask(secondVolumeTask2, operationID: "volume-two-2"), "second volume's next task attaches")
    let retiredResult = await coordinator.retire(secondVolume)
    check(retiredResult?.runningOperationID == "volume-two-2" &&
          retiredResult?.runningTaskCancellationSignalled == true && secondVolumeTask2.isCancelled,
          "retiring a second generation signals only its running task")
    await secondVolumeTask2.value
    async let finishAfterRetirement = coordinator.finishOperation(operationID: "volume-two-2")
    async let repeatRetirement = coordinator.retire(secondVolume)
    let completionRace = await (finishAfterRetirement, repeatRetirement)
    let secondVolumeAfterRace = await coordinator.snapshot(for: secondVolume)
    check(completionRace.0 && completionRace.1 != nil &&
          secondVolumeAfterRace?.state == .retired &&
          secondVolumeAfterRace?.runningOperationID == nil,
          "completion and repeated retirement serialize to one terminal lane state")
    check((await coordinator.snapshot(for: secondVolume))?.state == .retired, "retired lane remains permanently retired")
    check(!(await coordinator.registerRoot(secondVolume)), "retired generation cannot be reactivated")

    let replacementVolume = OperationRootKey.mountedVolume(generation: UUID())
    check(await coordinator.registerRoot(replacementVolume), "replacement generation receives a new independent lane")
    let replacementSnapshot = await coordinator.snapshot(for: replacementVolume)
    check(replacementSnapshot?.queuedOperationIDs.isEmpty == true && replacementSnapshot?.state == .active,
          "replacement generation inherits no queued work from retired generation")
    check(await coordinator.enqueue(operationID: "replacement-1", on: replacementVolume), "replacement generation accepts new work")

    let attachRaceTask = Task<Void, Never> {
        do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch {}
    }
    check(await coordinator.startNext(on: replacementVolume) == "replacement-1", "replacement lane starts its own operation")
    _ = await coordinator.quiesce(replacementVolume)
    check(!(await coordinator.attachRunningTask(attachRaceTask, operationID: "replacement-1")) && attachRaceTask.isCancelled,
          "task attaching after quiesce is cancelled and rejected")
    await attachRaceTask.value
    check(await coordinator.finishOperation(operationID: "replacement-1"), "late-attached cancelled task can be acknowledged")

    check((await coordinator.snapshot(for: home))?.state == .active, "retiring mounted roots never retires the home lane")

    if failures.isEmpty { return passed }
    fputs("FAIL: root-scoped operation coordinator: \(failures.joined(separator: ", "))\n", stderr)
    return 0
}
