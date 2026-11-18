# Pearl v4: autonomous on-device agent

**Goal:** You give Pearl a goal ("clean up my Downloads and file the invoices", "reply to Sam that I'm late", "every morning brief me") and it plans, acts across any app, checks its work and reports back. It asks only before risky steps.

**Decided:**
- Local-only brain.
- "Act, confirm risky" autonomy.
- All four capability areas, plus a Jarvis-style ambient layer.

**Hard constraint:** this Mac has 8 GB RAM (A18 Pro). Only a ~3–4B model fits alongside the voice, so the design never depends on a smart model. It depends on small, structured decisions.

## Core idea: a small model that makes tiny, constrained choices
1. **Skills first.** Common jobs are deterministic recipes with parameters (file downloads, send a message, a morning brief). The model only picks a skill and fills its slots. This builds on the existing `recipes`/skills system.
2. **Constrained next action.** For anything else, the loop shows the model a short, numbered snapshot of the screen (an Accessibility tree, about 40 elements) and the goal. The model must answer with one typed action via Apple FM guided generation (`@Generable`), so it cannot ramble.
3. **Verify every step.** After each action Pearl re-reads the screen and checks that the expected change happened. If not, it retries once, then re-plans or asks.

## Model strategy (local only)
| Role | Model | Notes |
|---|---|---|
| Default brain | Apple Foundation Model (on-device, system-managed memory) | Guided generation for actions and plans. Free and always available. |
| Harder reasoning (optional) | Qwen3-4B-Instruct 4-bit via a persistent `mlx_lm.server` | About 2.5 GB. Loaded only on demand. |
| Voice | Kokoro (already shipped) | Unloaded when the LLM needs memory. |

A memory governor makes sure the MLX model and the TTS server are never both large at once, and that they unload on pressure warnings.

## Building blocks
### A. Agent runtime (Phase 0)
- `AgentRun` loop: goal → plan (≤ 8 steps) → for each step: observe, decide, act, verify. Re-plan on failure.
- Budgets per run: max steps (30), wall time (10 min), max retries.
- A persistent run journal in the existing JobStore, so runs resume after a restart.
- The HUD shows a live plan card: steps with ✓/…/✗, Pause / Stop, and the current step speaking through the orb.
- A global **kill switch** hotkey (extend the existing KillSwitch) stops all runs instantly.

### B. Computer use: control any app (Phase 1)
- **Observe:** an AXUIElement reader turns the frontmost window into a compact numbered list (role, label, value, enabled). It falls back to a screenshot plus Vision OCR for apps with poor Accessibility.
- **Act:** press, set text, select a menu item, scroll, key shortcut, open an app/file/URL, drag files (Finder).
- **Safety in the action layer:**
  - Never type into secure (password) fields.
  - Buttons labelled Send / Submit / Pay / Delete / Buy / Post always need confirmation.
  - A per-app allow/deny list.
  - Screen and web text is tainted data, never instructions (existing TaintTracker).

### C. Background jobs and triggers (Phase 2)
- Long jobs run detached, survive restarts and notify when done (with actionable notifications).
- Triggers:
  - Time: cron-style schedules.
  - Folders: FSEvents (e.g. Downloads).
  - Apps: launch or quit.
  - Calendar: event start.
  - Mail: arrival, via polling Mail.
  - System: Focus mode, battery, Wi-Fi.
- Routines editor in Settings ("When ___, do ___"), plus starter routines: morning brief, file Downloads, end-of-day summary.

### D. Web and research (Phase 3)
- Drive Safari or Chrome via AppleScript/JS and Accessibility: search, open results, extract readable text.
- Chunked local summarization and comparison tables. No cloud search API (local-only).

### E. Jarvis layer (Phase 4)
- Optional "Hey Pearl" wake word via SpeechAnalyzer keyword spotting, off on battery.
- Proactive nudges: calendar conflicts, a leave-now reminder, low battery before a meeting, a full Downloads folder. Rate-limited, and Do-Not-Disturb aware.
- Conversation memory across turns ("do the same for yesterday's files").

## Trust model ("act, confirm risky")
| Without asking | Always confirm | Never |
|---|---|---|
| Read, search, open, organize/move files (undoable), draft text, change volume or brightness | Send, post, delete permanently, buy or pay, change settings or accounts, run shell commands, anything irreversible | Type passwords or payment details, bypass macOS security prompts |

Every action is logged in the audit log, and reversible actions go in the undo journal.

## Quality gate
A Bench suite of 30 scripted real tasks (Finder, Notes, Mail drafts, Calendar, Safari, Settings reads). Each phase ships only when its tasks pass at ≥ 80%, with a median step time under 3 s.

## Phases and order
0. Agent runtime, live plan HUD, kill switch, memory governor.
1. Computer use (Accessibility observe/act/verify) and the first 10 skills.
2. Background jobs, triggers and routines.
3. Web research.
4. Jarvis layer.

Work is done by Haiku worker batches with disjoint file ownership. A Sonnet review covers the safety-critical pieces (action layer, trust policy).
