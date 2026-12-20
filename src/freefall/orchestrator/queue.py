"""Real-time controllable task queue for batch & interactive desktop workflows.

Key properties:
- Visible live queue: every item has an id, title, status (`queued`, `active`,
  `waiting`, `done`, `cancelled`, `failed`), priority (`urgent` | `normal`),
  origin (`user` | `voice` | `model` | `batch`), epoch, optional batch_id,
  progress ratio, and short notes.
- Real-time insertion: users or the voice agent can append tasks or insert an
  urgent task at the head of the queue while another task is running.
- Real-time cancellation: any queued item is removed immediately; cancelling
  the active item triggers an abort callback at the next safe point (between
  actions, never mid-drag) and automatically advances to the next queued item.
- Monotonic `seq` on every mutation so clients stay reconciled with the brain.
"""

from __future__ import annotations

import time
from dataclasses import dataclass, field
from typing import Any, Literal

QueueStatus = Literal["queued", "active", "waiting", "done", "cancelled", "failed"]
QueuePriority = Literal["urgent", "normal"]
QueueOrigin = Literal["user", "voice", "model", "batch"]

TERMINAL_STATUSES = frozenset({"done", "cancelled", "failed"})


@dataclass
class QueuedTask:
    id: int
    title: str
    status: QueueStatus = "queued"
    priority: QueuePriority = "normal"
    origin: QueueOrigin = "user"
    epoch: int = 1
    batch_id: str | None = None
    mode: str | None = None
    hub_item_ids: list[str] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)
    steps_done: int = 0
    steps_total: int = 0
    error: str = ""
    created_at: float = field(default_factory=time.time)
    updated_at: float = field(default_factory=time.time)
    started_at: float | None = None
    ended_at: float | None = None

    def to_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "title": self.title,
            "status": self.status,
            "priority": self.priority,
            "origin": self.origin,
            "epoch": self.epoch,
            "batch_id": self.batch_id,
            "mode": self.mode,
            "hub_item_ids": list(self.hub_item_ids),
            "notes": self.notes[-6:],
            "steps_done": self.steps_done,
            "steps_total": self.steps_total,
            "error": self.error,
            "created_at": round(self.created_at, 3),
            "updated_at": round(self.updated_at, 3),
            "started_at": round(self.started_at, 3) if self.started_at is not None else None,
            "ended_at": round(self.ended_at, 3) if self.ended_at is not None else None,
        }


class LiveTaskQueue:
    """In-session live task queue with real-time insert, reorder, and cancel."""

    MAX_HISTORY = 120

    def __init__(self) -> None:
        self._next_id = 1
        self.seq = 0
        self._items: dict[int, QueuedTask] = {}
        self._order: list[int] = []  # pending/active order (head = next to run)
        self._history: list[int] = []  # completed/cancelled/failed ids

    def _bump(self) -> int:
        self.seq += 1
        return self.seq

    def add(
        self,
        title: str,
        *,
        priority: QueuePriority = "normal",
        origin: QueueOrigin = "user",
        epoch: int = 1,
        batch_id: str | None = None,
        mode: str | None = None,
        hub_item_ids: list[str] | None = None,
        insert_front: bool = False,
    ) -> QueuedTask:
        if len(self._order) >= 200:
            raise ValueError("任务队列已达上限（200 条），请先清理部分任务")
        clean = " ".join(str(title).split())[:500]
        if not clean:
            raise ValueError("task title cannot be empty")
        tid = self._next_id
        self._next_id += 1
        task = QueuedTask(
            id=tid,
            title=clean,
            status="queued",
            priority="urgent" if insert_front else priority,
            origin=origin,
            epoch=epoch,
            batch_id=batch_id,
            mode=mode,
            hub_item_ids=list(hub_item_ids or []),
        )
        self._items[tid] = task
        if insert_front or priority == "urgent":
            # Place directly after the currently active item (if any) so we
            # run immediately at the next safe point or after current finishes.
            pos = 1 if (self._order and self._items[self._order[0]].status in ("active", "waiting")) else 0
            self._order.insert(pos, tid)
        else:
            self._order.append(tid)
        self._bump()
        return task

    def add_batch(
        self,
        titles: list[str],
        *,
        origin: QueueOrigin = "batch",
        epoch: int = 1,
        batch_id: str | None = None,
        mode: str | None = None,
        hub_item_ids: list[str] | None = None,
    ) -> list[QueuedTask]:
        if len(titles) > 50:
            raise ValueError("单次批量任务最多 50 条")
        bid = batch_id or f"batch_{int(time.time() * 1000) % 1_000_000}"
        added: list[QueuedTask] = []
        for t in titles:
            if str(t).strip():
                added.append(
                    self.add(
                        t,
                        priority="normal",
                        origin=origin,
                        epoch=epoch,
                        batch_id=bid,
                        mode=mode,
                        hub_item_ids=hub_item_ids,
                    )
                )
        return added

    def get(self, task_id: int) -> QueuedTask | None:
        return self._items.get(task_id)

    def active(self) -> QueuedTask | None:
        for tid in self._order:
            t = self._items.get(tid)
            if t and t.status in ("active", "waiting"):
                return t
        return None

    def next_queued(self) -> QueuedTask | None:
        for tid in self._order:
            t = self._items.get(tid)
            if t and t.status == "queued":
                return t
        return None

    def start_next(self) -> QueuedTask | None:
        if self.active() is not None:
            return None
        nxt = self.next_queued()
        if nxt is None:
            return None
        now = time.time()
        nxt.status = "active"
        nxt.started_at = nxt.started_at or now
        nxt.updated_at = now
        self._bump()
        return nxt

    def mark_waiting(self, task_id: int, note: str = "") -> QueuedTask | None:
        t = self._items.get(task_id)
        if t is None or t.status in TERMINAL_STATUSES:
            return None
        t.status = "waiting"
        t.updated_at = time.time()
        if note:
            t.notes.append(note[:240])
        self._bump()
        return t

    def mark_active(self, task_id: int) -> QueuedTask | None:
        t = self._items.get(task_id)
        if t is None or t.status in TERMINAL_STATUSES:
            return None
        existing = self.active()
        if existing is not None and existing.id != task_id:
            return None
        now = time.time()
        t.status = "active"
        t.started_at = t.started_at or now
        t.updated_at = now
        if task_id in self._order:
            self._order.remove(task_id)
        self._order.insert(0, task_id)
        self._bump()
        return t

    def update_progress(
        self, task_id: int, *, steps_done: int | None = None, steps_total: int | None = None, note: str = ""
    ) -> QueuedTask | None:
        t = self._items.get(task_id)
        if t is None:
            return None
        if steps_done is not None:
            t.steps_done = max(0, int(steps_done))
        if steps_total is not None:
            t.steps_total = max(0, int(steps_total))
        if note:
            t.notes.append(note[:240])
            if len(t.notes) > 20:
                t.notes = t.notes[-20:]
        t.updated_at = time.time()
        self._bump()
        return t

    def finish(
        self, task_id: int, *, status: Literal["done", "failed"] = "done", note: str = "", error: str = ""
    ) -> QueuedTask | None:
        t = self._items.get(task_id)
        if t is None or t.status in TERMINAL_STATUSES:
            return None
        now = time.time()
        t.status = status
        t.ended_at = now
        t.updated_at = now
        if note:
            t.notes.append(note[:240])
        if error:
            t.error = error[:240]
        if task_id in self._order:
            self._order.remove(task_id)
        if task_id not in self._history:
            self._history.insert(0, task_id)
            self._prune_history()
        self._bump()
        return t

    def cancel(self, task_id: int, reason: str = "用户取消") -> tuple[QueuedTask | None, bool]:
        """Cancel a task by id. Returns `(task, was_active)`."""
        t = self._items.get(task_id)
        if t is None or t.status in TERMINAL_STATUSES:
            return None, False
        was_active = t.status in ("active", "waiting")
        now = time.time()
        t.status = "cancelled"
        t.ended_at = now
        t.updated_at = now
        if reason:
            t.notes.append(reason[:200])
        if task_id in self._order:
            self._order.remove(task_id)
        if task_id not in self._history:
            self._history.insert(0, task_id)
            self._prune_history()
        self._bump()
        return t, was_active

    def cancel_all(self, *, include_active: bool = True, reason: str = "已清空任务列表") -> tuple[list[int], bool]:
        cancelled: list[int] = []
        had_active = False
        for tid in list(self._order):
            t = self._items.get(tid)
            if t is None:
                continue
            if not include_active and t.status in ("active", "waiting"):
                continue
            done_task, was_active = self.cancel(tid, reason=reason)
            if done_task is not None:
                cancelled.append(tid)
                had_active = had_active or was_active
        return cancelled, had_active

    def cancel_by_epoch(
        self,
        max_epoch: int,
        *,
        origins: tuple[str, ...] = ("voice",),
        reason: str = "用户改口取消",
    ) -> tuple[list[int], bool]:
        """Cancel only tasks bound to <= max_epoch matching allowed origins (protects manual UI/batch tasks)."""
        cancelled: list[int] = []
        had_active = False
        for tid in list(self._order):
            t = self._items.get(tid)
            if t is None or t.epoch > max_epoch or t.origin not in origins:
                continue
            done_task, was_active = self.cancel(tid, reason=reason)
            if done_task is not None:
                cancelled.append(tid)
                had_active = had_active or was_active
        return cancelled, had_active

    def promote(self, task_id: int) -> QueuedTask | None:
        """Move a queued task to the front (right behind any active task)."""
        t = self._items.get(task_id)
        if t is None or t.status != "queued" or task_id not in self._order:
            return None
        self._order.remove(task_id)
        pos = 1 if (self._order and self._items[self._order[0]].status in ("active", "waiting")) else 0
        self._order.insert(pos, task_id)
        t.priority = "urgent"
        t.updated_at = time.time()
        self._bump()
        return t

    def reorder(self, queued_ids: list[int]) -> bool:
        """Reorder queued tasks cleanly while keeping any active task pinned at index 0."""
        active_ids = [tid for tid in self._order if self._items[tid].status in ("active", "waiting")]
        queued_set = [tid for tid in self._order if self._items[tid].status == "queued"]
        valid = [tid for tid in queued_ids if tid in queued_set]
        rest = [tid for tid in queued_set if tid not in valid]
        new_order = active_ids + valid + rest
        if new_order == self._order:
            return False
        self._order = new_order
        self._bump()
        return True

    def _prune_history(self) -> None:
        while len(self._history) > self.MAX_HISTORY:
            old = self._history.pop()
            self._items.pop(old, None)

    def snapshot(self, *, history_limit: int = 20) -> dict[str, Any]:
        live_items = [self._items[tid].to_dict() for tid in self._order if tid in self._items]
        recent_done = [self._items[tid].to_dict() for tid in self._history[:history_limit] if tid in self._items]
        active_item = self.active()
        queued_count = sum(1 for tid in self._order if self._items[tid].status == "queued")
        return {
            "seq": self.seq,
            "active_id": active_item.id if active_item else None,
            "queued_count": queued_count,
            "items": live_items,
            "history": recent_done,
        }

    def prompt_summary(self, limit: int = 8) -> str:
        """Compact, untrusted-safe summary injected into planner / Vivic Live context."""
        lines: list[str] = []
        for tid in self._order[:limit]:
            t = self._items[tid]
            badge = (
                "执行中"
                if t.status == "active"
                else "等待确认"
                if t.status == "waiting"
                else ("插队" if t.priority == "urgent" else "排队")
            )
            lines.append(f"#{t.id} [{badge}] {t.title}")
        if not lines:
            return "当前没有待办任务。"
        return "\n".join(lines)
