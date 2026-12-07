> Generated: 2026-12-06 | Base commit: 2c85900b6 | Token-lean codemap

# Chat, Transcripts, Composer & Skills

Chat mode turns live agent session logs (or host-indexed SQLite projections) into a UIKit-backed scrolling timeline with markdown, syntax-highlighted diffs, image thumbnails, blocked-action cards, and slash-command completion.

## Pipeline

```
Agent session files (Claude JSONL / Codex rollout / Agy / Pi / OpenCode / Grok / Devin / Amp / Droid)
  ├─ Fast path: Host Helper transcript-index SQLite -> ProjectedTranscriptClient -> ProjectedTranscriptSource
  └─ Direct path: SSH file reads -> ChatTranscriptSource / TranscriptFollower + per-agent *TranscriptLocator
        ▼
  Per-program Reducer -> ChatTranscript (Sources/Heeler/Chat/ChatTranscript.swift)
        ▼
  ChatConversationEngine -> AgentChatStore (@MainActor) + FileChatTranscriptCache
        ▼
  ChatRowBuilder -> ChatTimelineModel -> ChatTimelineController / ChatTimelineView (UIKit)
```

## Subsystems under `Sources/Heeler/Chat/`

| Folder | Key Files | Role |
|--------|-----------|------|
| `Conversation/` | `AgentChatStore.swift`, `ChatConversationEngine.swift`, `ChatCatchUp.swift`, `ChatSendWitness.swift`, `ChatBackgroundWork.swift` | `@MainActor` store, reconnect/recheck state machine, optimistic send witness, catch-up paging |
| `Source/` | `ProjectedTranscriptSource.swift`, `ProjectedTranscriptClient.swift`, `ChatTranscriptSource.swift`, `TranscriptFollower.swift`, `ChatHostFiles.swift`, `ChatImagePreviewReader.swift`, `*TranscriptLocator.swift`, `HerdrCoreSessionBinder*.swift` | Locates active conversation files per agent and streams incremental or projected transcript pages |
| `Timeline/` | `ChatTimelineController.swift`, `ChatTimelineView.swift`, `ChatTimelineModel.swift`, `ChatRowBuilder.swift`, `ChatRowView.swift`, `ChatFollowLatch.swift`, `ChatMarkdown.swift`, `ChatFileDiffView.swift`, `ChatImageThumbnail.swift` | High-FPS UIKit timeline, row diffing/memoization, sticky bottom follow latch, markdown and diff rendering |
| `Blocked/` | `BlockedCardStore.swift`, `BlockedCardView.swift`, `AnswerDelivery.swift`, `AgyDialogParser.swift`, `AgyDialogPlanner.swift` | Detects interactive permission/choice prompts across agents and delivers structured answers back to the pane |
| `Compose/` | `ChatCommandSuggestions.swift`, `ChatSendRules.swift`, `ChatDeliveryPolicy.swift`, `ChatComposerEchoes.swift`, `ChatStopPlan.swift` | Slash-command suggestion popup, send gating, echo matching, stop/interrupt planning |
| `Cache/` | `FileChatTranscriptCache.swift`, `ConsoleChatCache.swift`, `ChatTranscriptCache.swift` | On-disk LRU cache of rendered/parsed chat state for instant cold open |
| `Screen/` | `ANSIScreen.swift`, `AgyScreen.swift`, `AgyInputBoxDetector.swift`, `GrokScreen.swift` | Screen-scraping fallback for TUI prompts/input boxes when structured logs lag |
| `Swarm/` | `ChatSwarmLiveBar.swift`, `ChatSwarmSheet.swift`, `ChatSwarmTimeline.swift` | Inline swarm room status bar and timeline inside Chat mode |

## Per-Agent Reducers (`Sources/Heeler/Chat/<Agent>/`)

| Agent | Folder | Notable Files |
|-------|--------|---------------|
| Claude Code | `Claude/` | `ClaudeChainResolver.swift`, `ClaudePermissionMode.swift`, `ClaudeImagePaste.swift`, `ClaudeTeammateTranscript.swift` |
| Codex | `Codex/` | `CodexJSONPrefix.swift`, `CodexLineClassifier.swift`, `CodexLegacyReducer.swift`, `CodexModelCatalog.swift` |
| Antigravity | `Agy/` | `AgyStep.swift`, `AgyBackgroundWorkFollower.swift`, `AgySlashCommands.swift`, `AgyModelCatalog.swift` |
| OpenCode | `OpenCode/` | `OpenCodeProbe.swift`, `OpenCodeProbe+SQL.swift`, `OpenCodeRecordSource.swift` |
| Pi / Grok / Devin / Droid / Amp | `Pi/`, `Grok/`, `Devin/`, `Droid/`, `Amp/` | Dedicated `*TranscriptReducer.swift`, `*Dialog.swift`, `*InputBox.swift` |

## Skills & Composer (`Sources/Heeler/Skills/`, `Sources/Heeler/Console/`)

- `Sources/Heeler/Skills/AgentSkill.swift::SkillSourceCatalog`: maps each agent to host skill paths (Antigravity includes `~/.agents/skills`, `~/.gemini/antigravity-cli/skills`, `~/.gemini/config/skills`).
- `Sources/Heeler/Skills/SkillProbe.swift` + `SkillsPaneStore.swift::SkillsPaneStore`: SSH probe + YAML frontmatter parser (`SkillFrontmatter.swift`), pre-warmed on host connect with automatic retry on retryable transport errors.
- `Sources/Heeler/Console/AgentComposerView.swift`: shared Chat/Terminal composer bar, `/` command/skill popup (`ChatCommandSuggestions`), image attachments (`Sources/Heeler/Attachments/`), and voice input (`Sources/Heeler/VoiceInput/`).

## Key Invariants

- **Offline evidence never downgrades a followed conversation:** `AgentChatStore` treats `TransportError.sshUnreachable` / `CmuxFailure.notConnected` as transient offline state, and `sessionRecheckIsDue` breaks any `isAwaitingSession + transcriptReadFailure` deadlock automatically on reconnect.
- **LRU memory bounds:** Inactive chat stores shed cached timelines under memory pressure; active open agents prioritize cold-open projected pages first.
