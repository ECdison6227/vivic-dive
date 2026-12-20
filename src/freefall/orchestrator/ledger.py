"""Full-duplex causal revision ledger & playback tracker.

Adapted from Vivic's playback-progress & four-bucket isolation research:
- Every user intent or revision increments a monotonic `epoch` and `rev`.
- Assistant speech is tracked down to actual client-acknowledged playhead
  (`played_ms` / `chunk_id`), splitting facts into:
    1. `spoken_facts`: already heard by the user (if invalidated by a revision,
       emit a brief, explicit correction).
    2. `unspoken_facts`: queued or generated for a superseded epoch (physically
       isolated & suppressed — never leaked into the next spoken response).
    3. `active_actions`: mutations/tasks bound to the current valid epoch.
    4. `superseded_actions`: cancelled/stale tasks whose delayed callbacks or
       queued OS events MUST be dropped.
- Read-only operations (AX inspection, screen look, hub listing) may speculate
  under the latest partial intent, while mutating actions (click/type/send)
  must bind to a committed epoch and verify `is_epoch_valid(epoch)` right
  before execution on BOTH brain and client.
"""

from __future__ import annotations

import time
import uuid
from dataclasses import dataclass, field
from typing import Literal

ActionKind = Literal["read_only", "mutating", "high_risk"]
FactState = Literal["pending", "spoken", "superseded_unspoken", "superseded_needs_correction", "corrected"]


@dataclass
class TrackedFact:
    fact_id: str
    epoch: int
    task_id: int | None
    text: str
    run_id: str | None = None
    char_start: int = 0
    char_end: int = 0
    state: FactState = "pending"
    created_at: float = field(default_factory=time.monotonic)


@dataclass
class SpeechRun:
    run_id: str
    epoch: int
    full_text: str = ""
    chunk_durations_ms: dict[str, float] = field(default_factory=dict)
    chunk_char_ends: dict[str, int] = field(default_factory=dict)
    sent_ms: float = 0.0
    acked_ms: float = 0.0
    stopped_at_ms: float | None = None
    completed: bool = False
    interrupted: bool = False

    @property
    def played_ms(self) -> float:
        if self.stopped_at_ms is not None:
            return min(self.sent_ms, max(0.0, self.stopped_at_ms))
        if self.completed:
            return self.sent_ms
        return min(self.sent_ms, max(0.0, self.acked_ms))


@dataclass
class RevisionDirective:
    """What the orchestrator and voice front-end must do after a revision."""

    new_epoch: int
    superseded_epochs: list[int]
    cancel_task_ids: list[int]
    facts_to_correct: list[str]
    suppressed_unspoken_count: int
    stop_audio_run_id: str | None = None

    def system_context(self) -> str:
        """Compact, isolated system guidance for the voice model (never leaks
        suppressed unspoken facts)."""
        lines: list[str] = []
        if self.facts_to_correct:
            joined = "；".join(self.facts_to_correct[:3])
            lines.append(
                f"用户刚刚改口或打断了旧任务。此前已经播报给用户的旧结论（{joined}）已作废，"
                "请先用极短的一句话说明已按最新要求调整，再回应最新目标。"
            )
        if self.suppressed_unspoken_count > 0:
            lines.append("此前尚未播出的旧结果已彻底作废并移除，绝不要再提及旧目标或旧结果。")
        return "\n".join(lines)


class CausalLedger:
    """Single source of truth for full-duplex intent epochs, playback progress,
    and four-bucket isolation between valid and superseded work."""

    def __init__(self) -> None:
        self.epoch: int = 1
        self.utterance_rev: int = 0
        self.active_run: SpeechRun | None = None
        self.runs: dict[str, SpeechRun] = {}
        self.facts: list[TrackedFact] = []
        self.task_epochs: dict[int, int] = {}
        self.superseded_tasks: set[int] = set()
        self.superseded_epochs: set[int] = set()
        self._active_run_gate: str | None = None

    # ----------------------------------------------------------------- epochs
    def begin_utterance(self, *, is_revision: bool = False, cancel_tasks: list[int] | None = None) -> RevisionDirective:
        """Advance utterance revision; if `is_revision`, bump epoch and isolate
        all prior unspoken facts and superseded tasks."""
        self.utterance_rev += 1
        if not is_revision:
            return RevisionDirective(
                new_epoch=self.epoch,
                superseded_epochs=[],
                cancel_task_ids=[],
                facts_to_correct=[],
                suppressed_unspoken_count=0,
            )
        return self.revise(cancel_tasks=cancel_tasks)

    def revise(self, *, cancel_tasks: list[int] | None = None) -> RevisionDirective:
        """User changed their mind, interrupted, or cancelled active work."""
        old_epoch = self.epoch
        self.epoch += 1
        self.superseded_epochs.add(old_epoch)
        if len(self.superseded_epochs) > 512:
            keep = sorted(self.superseded_epochs)[-256:]
            self.superseded_epochs = set(keep)

        stop_run_id: str | None = None
        if self.active_run and not self.active_run.completed and not self.active_run.interrupted:
            self.active_run.interrupted = True
            stop_run_id = self.active_run.run_id
            self._active_run_gate = None

        to_cancel: list[int] = []
        if cancel_tasks is not None:
            for tid in cancel_tasks:
                self.superseded_tasks.add(tid)
                to_cancel.append(tid)
        else:
            for tid, ep in list(self.task_epochs.items()):
                if ep <= old_epoch and tid not in self.superseded_tasks:
                    self.superseded_tasks.add(tid)
                    to_cancel.append(tid)

        facts_to_correct: list[str] = []
        suppressed = 0
        for f in self.facts:
            if f.epoch > old_epoch:
                continue
            if f.task_id is not None and cancel_tasks is not None and f.task_id not in cancel_tasks:
                continue
            if f.state == "spoken":
                f.state = "superseded_needs_correction"
                facts_to_correct.append(f.text)
            elif f.state == "pending":
                f.state = "superseded_unspoken"
                suppressed += 1

        return RevisionDirective(
            new_epoch=self.epoch,
            superseded_epochs=[old_epoch],
            cancel_task_ids=to_cancel,
            facts_to_correct=facts_to_correct,
            suppressed_unspoken_count=suppressed,
            stop_audio_run_id=stop_run_id,
        )

    def bind_task(self, task_id: int, epoch: int | None = None) -> int:
        ep = self.epoch if epoch is None else epoch
        self.task_epochs[task_id] = ep
        if len(self.task_epochs) > 512:
            for old_tid in list(self.task_epochs.keys())[:-256]:
                self.task_epochs.pop(old_tid, None)
                self.superseded_tasks.discard(old_tid)
        self.superseded_tasks.discard(task_id)
        return ep

    def cancel_task(self, task_id: int) -> RevisionDirective:
        """Cancel one specific task without necessarily invalidating unrelated
        tasks in the same epoch."""
        self.superseded_tasks.add(task_id)
        facts_to_correct: list[str] = []
        suppressed = 0
        for f in self.facts:
            if f.task_id != task_id:
                continue
            if f.state == "spoken":
                f.state = "superseded_needs_correction"
                facts_to_correct.append(f.text)
            elif f.state == "pending":
                f.state = "superseded_unspoken"
                suppressed += 1
        return RevisionDirective(
            new_epoch=self.epoch,
            superseded_epochs=[],
            cancel_task_ids=[task_id],
            facts_to_correct=facts_to_correct,
            suppressed_unspoken_count=suppressed,
        )

    def is_task_valid(self, task_id: int | None, epoch: int | None = None) -> bool:
        if task_id is not None and task_id in self.superseded_tasks:
            return False
        if epoch is not None and epoch in self.superseded_epochs:
            return False
        if task_id is not None and task_id in self.task_epochs:
            if self.task_epochs[task_id] in self.superseded_epochs:
                return False
        return True

    def can_dispatch(
        self, kind: ActionKind, *, epoch: int, task_id: int | None = None, utterance_final: bool = True
    ) -> bool:
        """Causal dispatch gate:
        - `read_only` actions may run speculatively even on partial utterances,
          as long as their epoch/task is not superseded.
        - `mutating` / `high_risk` actions require a valid epoch AND a finalized
          utterance (or explicit tool invocation), preventing mid-sentence misfires.
        """
        if not self.is_task_valid(task_id, epoch):
            return False
        if kind == "read_only":
            return True
        return utterance_final and epoch == self.epoch

    # --------------------------------------------------------------- playback
    def start_run(self, run_id: str, *, epoch: int | None = None) -> SpeechRun:
        run = SpeechRun(run_id=run_id, epoch=self.epoch if epoch is None else epoch)
        self.runs[run_id] = run
        self.active_run = run
        self._active_run_gate = run_id
        # Bound history size
        if len(self.runs) > 64:
            oldest = next(iter(self.runs))
            if oldest != run_id:
                self.runs.pop(oldest, None)
        return run

    def should_forward_audio(self, run_id: str | None) -> bool:
        """Drop trailing binary audio from interrupted/superseded runs."""
        if run_id is None:
            return self._active_run_gate is not None
        if self._active_run_gate is None or run_id != self._active_run_gate:
            return False
        run = self.runs.get(run_id)
        if run is None or run.interrupted:
            return False
        return run.epoch not in self.superseded_epochs

    def register_audio_chunk(self, run_id: str, chunk_id: str, duration_ms: float, char_end: int | None = None) -> None:
        run = self.runs.get(run_id) or self.start_run(run_id)
        run.chunk_durations_ms[chunk_id] = max(0.0, float(duration_ms))
        run.sent_ms += max(0.0, float(duration_ms))
        if char_end is not None:
            run.chunk_char_ends[chunk_id] = max(0, int(char_end))

    def update_output_text(self, run_id: str, text: str) -> None:
        run = self.runs.get(run_id) or self.start_run(run_id)
        run.full_text = text

    def ack_chunk(self, run_id: str, chunk_id: str) -> float:
        ms, _ = self.ack_chunk_resolved(run_id, chunk_id)
        return ms

    def ack_chunk_resolved(self, run_id: str, chunk_id: str) -> tuple[float, str | None]:
        """Acknowledge a played chunk by exact gateway chunk_id, or FIFO next unacked chunk."""
        run = self.runs.get(run_id)
        if run is None:
            return 0.0, None
        resolved_id: str | None = None
        dur = 0.0
        if chunk_id and chunk_id in run.chunk_durations_ms:
            resolved_id = chunk_id
            dur = run.chunk_durations_ms.pop(chunk_id, 0.0)
        elif run.chunk_durations_ms:
            resolved_id = next(iter(run.chunk_durations_ms))
            dur = run.chunk_durations_ms.pop(resolved_id, 0.0)
        run.acked_ms = min(run.sent_ms, run.acked_ms + dur)
        char_end = run.chunk_char_ends.get(resolved_id) if resolved_id else None
        if char_end is not None:
            self._mark_spoken_up_to(run_id, char_end)
        elif run.full_text and run.sent_ms > 0:
            est = int(len(run.full_text) * min(1.0, run.acked_ms / run.sent_ms))
            self._mark_spoken_up_to(run_id, est)
        return run.acked_ms, resolved_id

    def mark_playback_completed(self, run_id: str) -> None:
        run = self.runs.get(run_id)
        if run is None:
            return
        run.completed = True
        run.acked_ms = run.sent_ms
        self._mark_spoken_up_to(run_id, len(run.full_text) + 1)

    def mark_playback_stopped(self, run_id: str, played_audio_ms: float) -> str:
        run = self.runs.get(run_id)
        if run is None:
            return ""
        run.stopped_at_ms = max(0.0, float(played_audio_ms))
        run.interrupted = True
        if self._active_run_gate == run_id:
            self._active_run_gate = None
        ratio = (run.stopped_at_ms / run.sent_ms) if run.sent_ms > 0 else 0.0
        heard_chars = int(len(run.full_text) * min(1.0, max(0.0, ratio)))
        self._mark_spoken_up_to(run_id, heard_chars)
        return run.full_text[:heard_chars]

    # ------------------------------------------------------------------ facts
    def record_fact(
        self,
        text: str,
        *,
        task_id: int | None = None,
        epoch: int | None = None,
        run_id: str | None = None,
        char_start: int = 0,
        char_end: int = 0,
        already_spoken: bool = False,
    ) -> TrackedFact:
        fact = TrackedFact(
            fact_id="f_" + uuid.uuid4().hex[:10],
            epoch=self.epoch if epoch is None else epoch,
            task_id=task_id,
            text=text.strip()[:240],
            run_id=run_id,
            char_start=char_start,
            char_end=char_end or len(text),
            state="spoken" if already_spoken else "pending",
        )
        self.facts.append(fact)
        if len(self.facts) > 120:
            self.facts = self.facts[-120:]
        return fact

    def _mark_spoken_up_to(self, run_id: str, char_pos: int) -> None:
        for f in self.facts:
            if f.run_id == run_id and f.state == "pending" and char_pos >= max(1, f.char_start + 2):
                f.state = "spoken"

    def pending_corrections(self) -> list[TrackedFact]:
        return [f for f in self.facts if f.state == "superseded_needs_correction"]

    def mark_corrections_delivered(self) -> None:
        for f in self.facts:
            if f.state == "superseded_needs_correction":
                f.state = "corrected"

    def should_speak_commentary(self, task_id: int | None, epoch: int | None = None) -> bool:
        """Physical isolation gate: never vocalize results from cancelled or
        superseded tasks."""
        return self.is_task_valid(task_id, epoch)

    def snapshot(self) -> dict:
        return {
            "epoch": self.epoch,
            "utterance_rev": self.utterance_rev,
            "active_run_id": self.active_run.run_id if self.active_run else None,
            "pending_corrections": [f.text for f in self.pending_corrections()],
            "superseded_tasks": sorted(self.superseded_tasks)[-20:],
        }
