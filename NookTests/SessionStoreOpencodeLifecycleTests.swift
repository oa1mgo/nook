import Combine
import XCTest
@testable import Nook

@MainActor
final class SessionStoreOpencodeLifecycleTests: XCTestCase {
    override func tearDown() async throws {
        await SessionStore.shared.resetForTesting()
        try await super.tearDown()
    }

    private func startProcessingSession(_ store: SessionStore, id: String) async {
        await store.process(.opencodePromptSubmitted(sessionId: id, cwd: "/tmp/proj", prompt: "hello"))
    }

    /// 权限提示通知是延迟发的：手动审批时仍会响（用户需要被叫回来看），
    /// 但不会在 asked 的同一刻就响。
    func testPermissionPromptNotificationIsDelayed() async throws {
        let store = SessionStore.shared
        await store.resetForTesting()
        await store.setPermissionPromptNotificationDelayForTesting(50_000_000)  // 50ms
        let recorder = NotificationRecorder()
        let cancellable = store.completionNotificationsPublisher.sink { recorder.record($0) }
        defer { cancellable.cancel() }

        await startProcessingSession(store, id: "prompt-delay")
        await store.process(.opencodePermissionRequested(
            sessionId: "prompt-delay", cwd: "/tmp/proj", permission: "bash",
            requestId: "per_1", toolUseId: "call-1", input: [:], inputSummary: nil, alwaysPatterns: []))

        XCTAssertTrue(recorder.snapshot().isEmpty, "prompt notification must be held")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(recorder.snapshot().count, 1)
    }

    /// opencode 的会话标题（info.title）必须落到 conversationInfo.summary，
    /// 否则 peek / 会话列表只能退化显示 cwd 目录名。空白标题被忽略。
    func testSessionTitleUpdatesConversationSummary() async {
        let store = SessionStore.shared
        await store.resetForTesting()
        await startProcessingSession(store, id: "titled")

        await store.process(.opencodeSessionTitle(sessionId: "titled", title: "Fix peek status"))
        let titled = await store.session(for: "titled")
        XCTAssertEqual(titled?.conversationInfo.summary, "Fix peek status")

        await store.process(.opencodeSessionTitle(sessionId: "titled", title: "   "))
        let unchanged = await store.session(for: "titled")
        XCTAssertEqual(unchanged?.conversationInfo.summary, "Fix peek status")
    }

    /// `opencode run --auto` 会在毫秒级返回 `permission.replied`：此时用户
    /// 根本没机会看到审批条，提示音必须被取消，只保留真正完成时的通知。
    func testPermissionRepliedCancelsPromptNotification() async throws {
        let store = SessionStore.shared
        await store.resetForTesting()
        await store.setPermissionPromptNotificationDelayForTesting(50_000_000)  // 50ms
        let recorder = NotificationRecorder()
        let cancellable = store.completionNotificationsPublisher.sink { recorder.record($0) }
        defer { cancellable.cancel() }

        await startProcessingSession(store, id: "prompt-cancel")
        await store.process(.opencodePermissionRequested(
            sessionId: "prompt-cancel", cwd: "/tmp/proj", permission: "external_directory",
            requestId: "per_1", toolUseId: nil, input: [:], inputSummary: nil, alwaysPatterns: ["/tmp/*"]))
        await store.process(.opencodePermissionReplied(sessionId: "prompt-cancel", requestId: "per_1", reply: "once"))

        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(recorder.snapshot().isEmpty, "auto-answered prompts must not ring")
    }

    /// `status=idle` 与 `session.idle` 双发会产生两条 `.stop`。第二条不得再发完成通知。
    func testDuplicateStopNotifiesExactlyOnce() async {
        let store = SessionStore.shared
        await store.resetForTesting()
        let recorder = NotificationRecorder()
        let cancellable = store.completionNotificationsPublisher.sink { recorder.record($0) }
        defer { cancellable.cancel() }

        await startProcessingSession(store, id: "dup")
        await store.process(.opencodeStopped(sessionId: "dup", cwd: "/tmp/proj"))
        await store.process(.opencodeStopped(sessionId: "dup", cwd: "/tmp/proj"))

        let session = await store.session(for: "dup")
        XCTAssertEqual(session?.phase, .idle)
        XCTAssertEqual(recorder.snapshot().count, 1)
    }

    /// 等待用户输入时收到 `.stop` 不能把会话打成 idle（否则问题面板被关掉）。
    func testStopWhileWaitingForInputKeepsWaitingPhase() async {
        let store = SessionStore.shared
        await store.resetForTesting()
        let recorder = NotificationRecorder()
        let cancellable = store.completionNotificationsPublisher.sink { recorder.record($0) }
        defer { cancellable.cancel() }

        await startProcessingSession(store, id: "waiting")
        await store.process(.opencodeWaitingForUserInput(
            sessionId: "waiting",
            cwd: "/tmp/proj",
            toolUseId: "tool-1",
            questions: [],
            requestId: "que_1"
        ))
        await store.process(.opencodeStopped(sessionId: "waiting", cwd: "/tmp/proj"))

        let session = await store.session(for: "waiting")
        XCTAssertTrue(session?.phase.isWaitingForInput == true)
        XCTAssertTrue(recorder.snapshot().isEmpty)
    }

    /// 审批条挂起时同理：`.stop` 不得清掉 waitingForApproval，也不能吞掉
    /// 落在通知窗口内的延迟审批提醒。它的回收出口是 600s quiet-expiry。
    func testStopWhileWaitingForApprovalKeepsPhase() async throws {
        let store = SessionStore.shared
        await store.resetForTesting()
        await store.setPermissionPromptNotificationDelayForTesting(150_000_000)  // 150ms
        let recorder = NotificationRecorder()
        let cancellable = store.completionNotificationsPublisher.sink { recorder.record($0) }
        defer { cancellable.cancel() }

        await startProcessingSession(store, id: "approval")
        await store.process(.opencodePermissionRequested(
            sessionId: "approval",
            cwd: "/tmp/proj",
            permission: "bash",
            requestId: "per_1",
            toolUseId: "call-1",
            input: [:],
            inputSummary: nil,
            alwaysPatterns: []
        ))
        let notificationsBeforeStop = recorder.snapshot().count
        XCTAssertEqual(notificationsBeforeStop, 0, "prompt notification must still be held before stop")
        await store.process(.opencodeStopped(sessionId: "approval", cwd: "/tmp/proj"))

        let session = await store.session(for: "approval")
        XCTAssertTrue(session?.phase.isWaitingForApproval == true)
        XCTAssertEqual(recorder.snapshot().count, notificationsBeforeStop)

        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(
            recorder.snapshot().count, 1,
            "stop while still waiting for approval must preserve the delayed prompt notification"
        )
    }

    /// opencode 自己应答权限（TUI 里点、另一个 client，或 `opencode run --auto`
    /// 自动回 "once"）时，`permission.replied` 是唯一的解除信号：toolUseId 为
    /// nil 的 permission（如 external_directory）没有 tool 完成事件可兜底。
    func testPermissionRepliedClearsWaitingPhase() async {
        let store = SessionStore.shared
        await store.resetForTesting()
        await startProcessingSession(store, id: "replied")
        await store.process(.opencodePermissionRequested(
            sessionId: "replied", cwd: "/tmp/proj", permission: "external_directory",
            requestId: "per_1", toolUseId: nil, input: [:], inputSummary: nil, alwaysPatterns: []))

        var session = await store.session(for: "replied")
        XCTAssertTrue(session?.phase.isWaitingForApproval == true)

        await store.process(.opencodePermissionReplied(sessionId: "replied", requestId: "per_1", reply: "once"))
        session = await store.session(for: "replied")
        XCTAssertEqual(session?.phase, .processing)
    }

    /// 等待超过 90s（例如 external_directory 没有 tool call，等待 120s 后在 TUI
    /// 允许或拒绝）时，有效的审批决定必须刷新 lastActivity，否则下一次静默检查会
    /// 立即把刚恢复的会话标为 idle。
    func testPermissionRepliedRefreshesLastActivityAndSurvivesQuietRecheck() async {
        let store = SessionStore.shared
        await store.resetForTesting()

        for (id, reply) in [("replied-allow-quiet", "once"), ("replied-reject-quiet", "reject")] {
            await startProcessingSession(store, id: id)
            await store.process(.opencodePermissionRequested(
                sessionId: id, cwd: "/tmp/proj", permission: "external_directory",
                requestId: "per_1", toolUseId: nil, input: [:], inputSummary: nil, alwaysPatterns: []))
            await store.setLastActivityForTesting(sessionId: id, secondsAgo: 120)

            await store.process(.opencodePermissionReplied(sessionId: id, requestId: "per_1", reply: reply))
            await store.recheckAllSessionsForTesting()

            let session = await store.session(for: id)
            XCTAssertEqual(
                session?.phase, .processing,
                "valid permission reply (\(reply)) after 120s must refresh lastActivity and stay processing"
            )
        }
    }

    /// requestID 不匹配（Nook 自己的回复路径已推进 phase，或上一请求迟到）时必须
    /// 幂等忽略：既不能误伤仍在等待的新审批（B），也不能取消 B 在通知窗口内的提醒。
    func testPermissionRepliedWithUnknownRequestIdIsIgnored() async throws {
        let store = SessionStore.shared
        await store.resetForTesting()
        await store.setPermissionPromptNotificationDelayForTesting(150_000_000)  // 150ms
        let recorder = NotificationRecorder()
        let cancellable = store.completionNotificationsPublisher.sink { recorder.record($0) }
        defer { cancellable.cancel() }

        await startProcessingSession(store, id: "replied-stale")
        await store.process(.opencodePermissionRequested(
            sessionId: "replied-stale", cwd: "/tmp/proj", permission: "bash",
            requestId: "per_A", toolUseId: "call-1", input: [:], inputSummary: nil, alwaysPatterns: []))
        await store.process(.opencodePermissionRequested(
            sessionId: "replied-stale", cwd: "/tmp/proj", permission: "bash",
            requestId: "per_B", toolUseId: "call-2", input: [:], inputSummary: nil, alwaysPatterns: []))

        await store.process(.opencodePermissionReplied(sessionId: "replied-stale", requestId: "per_A", reply: "once"))

        let session = await store.session(for: "replied-stale")
        XCTAssertTrue(session?.phase.isWaitingForApproval == true)
        XCTAssertEqual(session?.activePermission?.opencodeRequestId, "per_B")
        XCTAssertTrue(recorder.snapshot().isEmpty, "prompt notification for B must still be held when late reply for A arrives")

        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(
            recorder.snapshot().count, 1,
            "late reply for request A must not cancel request B's delayed prompt notification"
        )
    }

    /// `.stop` 之后如果有一个 chat item 抢在第二条 `.stop` 之前把 phase
    /// 拉回 `.processing`，第二条 `.stop` 不得再发通知。闩锁按「轮」重置，
    /// 不依赖 phase。
    func testDuplicateStopAfterLateChatItemNotifiesOnce() async {
        let store = SessionStore.shared
        await store.resetForTesting()
        let recorder = NotificationRecorder()
        let cancellable = store.completionNotificationsPublisher.sink { recorder.record($0) }
        defer { cancellable.cancel() }

        await startProcessingSession(store, id: "late")
        await store.process(.opencodeStopped(sessionId: "late", cwd: "/tmp/proj"))
        await store.process(.realtimeChatItemBatch([
            ChatItemUpdate(
                id: "late-text",
                sessionId: "late",
                block: .assistantText("late chunk"),
                ordering: .timestamp(Date()),
                mutation: .insert,
                provider: .opencode
            )
        ]))
        let reactivated = await store.session(for: "late")
        XCTAssertEqual(reactivated?.phase, .processing, "late assistant text must re-enter processing")
        await store.process(.opencodeStopped(sessionId: "late", cwd: "/tmp/proj"))

        let session = await store.session(for: "late")
        XCTAssertEqual(session?.phase, .idle)
        XCTAssertEqual(recorder.snapshot().count, 1)
        XCTAssertEqual(recorder.snapshot().map(\.sessionId), ["late"])
    }

    /// 新的一轮必须重新武装通知闩锁。
    func testNewTurnAfterCompletionNotifiesAgain() async {
        let store = SessionStore.shared
        await store.resetForTesting()
        let recorder = NotificationRecorder()
        let cancellable = store.completionNotificationsPublisher.sink { recorder.record($0) }
        defer { cancellable.cancel() }

        await startProcessingSession(store, id: "again")
        await store.process(.opencodeStopped(sessionId: "again", cwd: "/tmp/proj"))
        await startProcessingSession(store, id: "again")
        await store.process(.opencodeStopped(sessionId: "again", cwd: "/tmp/proj"))

        XCTAssertEqual(recorder.snapshot().count, 2)
    }

    /// question.rejected 后 .stop 能正常收尾（不再卡在 waitingForInput），且旧问题上下文被清空。
    func testQuestionRejectedThenStopEndsTurn() async {
        let store = SessionStore.shared
        await store.resetForTesting()
        await startProcessingSession(store, id: "qrej")
        await store.process(.opencodeWaitingForUserInput(
            sessionId: "qrej", cwd: "/tmp/proj", toolUseId: "tool-1", questions: [
                QuestionItem(
                    question: "Continue?",
                    header: nil,
                    options: [QuestionOption(label: "Yes", description: nil)],
                    multiple: false,
                    custom: true
                )
            ], requestId: "que_1"))
        let waiting = await store.session(for: "qrej")
        XCTAssertEqual(waiting?.pendingQuestionContext?.requestId, "que_1")

        await store.process(.opencodeProcessingStarted(sessionId: "qrej", cwd: "/tmp/proj"))
        let resumed = await store.session(for: "qrej")
        XCTAssertEqual(resumed?.phase, .processing)
        XCTAssertNil(resumed?.pendingQuestionContext, "leaving waitingForInput must clear stale question context")

        await store.process(.opencodeStopped(sessionId: "qrej", cwd: "/tmp/proj"))

        let session = await store.session(for: "qrej")
        XCTAssertEqual(session?.phase, .idle)
    }

    /// 即使 `question.replied` / `question.rejected` 丢包、由后续实时 chat item 把
    /// phase 拉回 `.processing`，旧问题的 `pendingQuestionContext` 也必须清空，
    /// 防止下一轮 DEFENSIVE 路径（requestId == nil）误继承上一轮的 requestId。
    func testRealtimeChatItemLeavingWaitingForInputClearsStaleQuestionContext() async {
        let store = SessionStore.shared
        await store.resetForTesting()
        await startProcessingSession(store, id: "q-stale-ctx")
        await store.process(.opencodeWaitingForUserInput(
            sessionId: "q-stale-ctx",
            cwd: "/tmp/proj",
            toolUseId: "call-1",
            questions: [
                QuestionItem(
                    question: "First?",
                    header: nil,
                    options: [QuestionOption(label: "Yes", description: nil)],
                    multiple: false,
                    custom: true
                )
            ],
            requestId: "que_old"
        ))

        await store.process(.realtimeChatItemBatch([
            ChatItemUpdate(
                id: "after-answer-text",
                sessionId: "q-stale-ctx",
                block: .assistantText("continuing after answer"),
                ordering: .timestamp(Date()),
                mutation: .insert,
                provider: .opencode
            )
        ]))

        let resumed = await store.session(for: "q-stale-ctx")
        XCTAssertEqual(resumed?.phase, .processing)
        XCTAssertNil(resumed?.pendingQuestionContext)

        await store.process(.opencodeWaitingForUserInput(
            sessionId: "q-stale-ctx",
            cwd: "/tmp/proj",
            toolUseId: "call-2",
            questions: [
                QuestionItem(
                    question: "Second?",
                    header: nil,
                    options: [QuestionOption(label: "No", description: nil)],
                    multiple: false,
                    custom: true
                )
            ],
            requestId: nil
        ))

        let nextQuestion = await store.session(for: "q-stale-ctx")
        XCTAssertEqual(nextQuestion?.phase, .waitingForInput)
        XCTAssertNil(nextQuestion?.pendingQuestionContext?.requestId, "new defensive question must not inherit stale requestId")
        XCTAssertEqual(nextQuestion?.pendingQuestionContext?.toolUseId, "call-2")
    }

    /// 端到端链路：`question.asked` 与 `question.rejected` 均经 OpencodeHookAdapter
    /// → SessionStore → SessionMonitor 推送实时快照，面板按 sessionId 读取实时状态后
    /// 立即退出并阻止旧请求再次提交。
    func testExternalQuestionRejectedPropagatesToLiveSessionMonitorAndDismissesPanel() async throws {
        let store = SessionStore.shared
        await store.resetForTesting()

        let sessionId = "qrej-live-\(UUID().uuidString)"
        let monitor = SessionMonitor()
        let waitingArrived = expectation(description: "SessionMonitor receives waitingForInput")
        let rejectedArrived = expectation(description: "SessionMonitor receives processing after question.rejected")
        var didSeeWaiting = false
        var didSeeRejected = false
        let cancellable = monitor.$instances.sink { instances in
            guard let live = QuestionPanelLiveState.liveSession(for: sessionId, in: instances) else { return }
            if !didSeeWaiting, live.phase == .waitingForInput, live.pendingQuestionContext?.requestId == "que_live_1" {
                didSeeWaiting = true
                waitingArrived.fulfill()
            } else if didSeeWaiting, !didSeeRejected, live.phase == .processing {
                didSeeRejected = true
                rejectedArrived.fulfill()
            }
        }
        defer { cancellable.cancel() }

        func feed(_ events: [OpencodeSessionEvent]) async {
            for event in events {
                switch event {
                case .sessionStart(let sid, let cwd, let provisional, let pid):
                    await store.process(.opencodeSessionStarted(sessionId: sid, cwd: cwd, provisional: provisional, pid: pid))
                case .processingStarted(let sid, let cwd):
                    await store.process(.opencodeProcessingStarted(sessionId: sid, cwd: cwd))
                case .waitingForUserInput(let sid, let cwd, let toolUseId, let questions, let requestId):
                    await store.process(.opencodeWaitingForUserInput(
                        sessionId: sid, cwd: cwd, toolUseId: toolUseId, questions: questions, requestId: requestId
                    ))
                default:
                    break
                }
            }
        }

        let busyAdapted = OpencodeHookAdapter.adapt(OpencodeHookEnvelope(
            origin: "opencode",
            type: "session.status",
            properties: [
                "sessionID": AnyCodable(sessionId),
                "cwd": AnyCodable("/tmp/proj"),
                "status": AnyCodable(["type": "busy"]),
            ]
        ))
        await feed(busyAdapted)

        let askedAdapted = OpencodeHookAdapter.adapt(OpencodeHookEnvelope(
            origin: "opencode",
            type: "question.asked",
            properties: [
                "sessionID": AnyCodable(sessionId),
                "cwd": AnyCodable("/tmp/proj"),
                "id": AnyCodable("que_live_1"),
                "tool": AnyCodable(["callID": "tool-live-1"]),
                "questions": AnyCodable([[
                    "question": "Proceed?",
                    "options": [["label": "Yes"]],
                ] as [String: Any]]),
            ]
        ))
        await feed(askedAdapted)
        await fulfillment(of: [waitingArrived], timeout: 2)

        let waitingLive = QuestionPanelLiveState.liveSession(for: sessionId, in: monitor.instances)
        XCTAssertFalse(QuestionPanelLiveState.shouldDismiss(liveSession: waitingLive, activeRequestId: "que_live_1"))
        XCTAssertTrue(QuestionPanelLiveState.canSubmit(
            liveSession: waitingLive,
            activeRequestId: "que_live_1",
            supportsInlineAnswer: true
        ))

        let rejectedAdapted = OpencodeHookAdapter.adapt(OpencodeHookEnvelope(
            origin: "opencode",
            type: "question.rejected",
            properties: [
                "sessionID": AnyCodable(sessionId),
                "cwd": AnyCodable("/tmp/proj"),
                "requestID": AnyCodable("que_live_1"),
            ]
        ))
        XCTAssertFalse(rejectedAdapted.contains { event in
            if case .sessionStart = event { return true }
            return false
        }, "session already registered by question.asked should not emit synthetic sessionStart on question.rejected")
        await feed(rejectedAdapted)
        await fulfillment(of: [rejectedArrived], timeout: 2)

        let rejectedLive = QuestionPanelLiveState.liveSession(for: sessionId, in: monitor.instances)
        XCTAssertEqual(rejectedLive?.phase, .processing)
        XCTAssertNil(rejectedLive?.pendingQuestionContext)
        XCTAssertTrue(QuestionPanelLiveState.shouldDismiss(liveSession: rejectedLive, activeRequestId: "que_live_1"))
        XCTAssertFalse(QuestionPanelLiveState.canSubmit(
            liveSession: rejectedLive,
            activeRequestId: "que_live_1",
            supportsInlineAnswer: true
        ))
    }

    /// status=busy（processingStarted）也必须重新武装通知闩锁（TUI 轮次路径）。
    func testProcessingStartedReArmsCompletionNotification() async {
        let store = SessionStore.shared
        await store.resetForTesting()
        let recorder = NotificationRecorder()
        let cancellable = store.completionNotificationsPublisher.sink { recorder.record($0) }
        defer { cancellable.cancel() }

        await startProcessingSession(store, id: "busy")
        await store.process(.opencodeStopped(sessionId: "busy", cwd: "/tmp/proj"))
        await store.process(.opencodeProcessingStarted(sessionId: "busy", cwd: "/tmp/proj"))
        await store.process(.opencodeStopped(sessionId: "busy", cwd: "/tmp/proj"))

        XCTAssertEqual(recorder.snapshot().count, 2)
    }

    func testActiveQuietExpiryMarksOpencodeIdle() async {
        let store = SessionStore.shared
        await store.resetForTesting()
        await startProcessingSession(store, id: "quiet")
        await store.setLastActivityForTesting(sessionId: "quiet", secondsAgo: 120)
        await store.recheckAllSessionsForTesting()

        let session = await store.session(for: "quiet")
        XCTAssertEqual(session?.phase, .idle)
        XCTAssertNil(session?.completionNotificationAt)
        XCTAssertTrue(session?.toolTracker.inProgress.isEmpty == true)
    }

    func testRunningToolGetsLongerQuietWindow() async {
        let store = SessionStore.shared
        await store.resetForTesting()
        await startProcessingSession(store, id: "tool")
        await store.process(.realtimeChatItemBatch([
            ChatItemUpdate(
                id: "call-1",
                sessionId: "tool",
                block: .toolCall(makeToolCall(id: "call-1", status: .running)),
                ordering: .timestamp(Date()),
                mutation: .insert,
                provider: .opencode
            )
        ]))
        await store.setLastActivityForTesting(sessionId: "tool", secondsAgo: 120)
        await store.recheckAllSessionsForTesting()

        let stillRunning = await store.session(for: "tool")
        XCTAssertEqual(stillRunning?.phase, .processing, "running tool must not expire at 90s")

        await store.setLastActivityForTesting(sessionId: "tool", secondsAgo: 700)
        await store.recheckAllSessionsForTesting()
        let expired = await store.session(for: "tool")
        XCTAssertEqual(expired?.phase, .idle)
        let tool = expired?.chatItems.compactMap { item -> ToolCallItem? in
            if case .toolCall(let t) = item.type { return t }
            return nil
        }.first
        XCTAssertEqual(tool?.status, .interrupted)
    }

    /// waitingForInput 是用户可能真的要思考很久的状态：不自动过期。
    func testWaitingForInputIsNotExpired() async {
        let store = SessionStore.shared
        await store.resetForTesting()
        await startProcessingSession(store, id: "wait")
        await store.process(.opencodeWaitingForUserInput(
            sessionId: "wait", cwd: "/tmp/proj", toolUseId: "tool-1", questions: [], requestId: "que_1"))
        await store.setLastActivityForTesting(sessionId: "wait", secondsAgo: 700)
        await store.recheckAllSessionsForTesting()

        let session = await store.session(for: "wait")
        XCTAssertTrue(session?.phase.isWaitingForInput == true)
    }

    /// waitingForApproval 不能永久卡住：120s 不动，700s 回收为 idle。
    func testWaitingForApprovalExpiresAfterLongWindow() async {
        let store = SessionStore.shared
        await store.resetForTesting()
        await startProcessingSession(store, id: "appr-quiet")
        await store.process(.realtimeChatItemBatch([
            ChatItemUpdate(
                id: "call-1",
                sessionId: "appr-quiet",
                block: .toolCall(makeToolCall(id: "call-1", status: .waitingForApproval)),
                ordering: .timestamp(Date()),
                mutation: .insert,
                provider: .opencode
            )
        ]))
        await store.process(.opencodePermissionRequested(
            sessionId: "appr-quiet", cwd: "/tmp/proj", permission: "bash", requestId: "per_1",
            toolUseId: "call-1", input: [:], inputSummary: nil, alwaysPatterns: []))
        await store.setLastActivityForTesting(sessionId: "appr-quiet", secondsAgo: 120)
        await store.recheckAllSessionsForTesting()

        let waiting = await store.session(for: "appr-quiet")
        XCTAssertTrue(waiting?.phase.isWaitingForApproval == true)

        await store.setLastActivityForTesting(sessionId: "appr-quiet", secondsAgo: 700)
        await store.recheckAllSessionsForTesting()
        let expired = await store.session(for: "appr-quiet")
        XCTAssertEqual(expired?.phase, .idle)
        let expiredTool = expired?.chatItems.compactMap { item -> ToolCallItem? in
            if case .toolCall(let t) = item.type { return t }
            return nil
        }.first
        XCTAssertEqual(expiredTool?.status, .interrupted,
                       "approval tool must not stay in waitingForApproval after phase expires")
    }

    /// 阈值是严格大于：89s 不回收，91s 回收。
    func testActiveQuietExpiryBoundaryIsExclusive() async {
        let store = SessionStore.shared
        await store.resetForTesting()
        await startProcessingSession(store, id: "boundary")

        await store.setLastActivityForTesting(sessionId: "boundary", secondsAgo: 89)
        await store.recheckAllSessionsForTesting()
        let notYet = await store.session(for: "boundary")
        XCTAssertEqual(notYet?.phase, .processing)

        await store.setLastActivityForTesting(sessionId: "boundary", secondsAgo: 91)
        await store.recheckAllSessionsForTesting()
        let expired = await store.session(for: "boundary")
        XCTAssertEqual(expired?.phase, .idle)
    }
}
