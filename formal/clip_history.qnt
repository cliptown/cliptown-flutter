// ClipTown history: feed merge, quick-paste surprise, retention (item 9).
//
// Three small models of the data-plane state machines added with the local
// SQLite history. Each mirrors a Dart implementation and the property tests
// that check that implementation against a from-scratch specification:
//
//   feed       lib/history/feed/clip_feed.dart          test/clip_feed_test.dart
//   quick      lib/quick_paste/quick_paste_controller.dart
//                                               test/quick_paste_controller_test.dart
//   retention  lib/history/storage/eviction_planner.dart
//                                               test/local_clip_database_test.dart
//
// Bounded: two ids, two contents, three origins, four retained items.
module clip_history {
  // ---------------------------------------------------------------------
  // Feed: sources report (id, content); the view is derived.

  // Priority order: 0 = local memory, 1 = bluetooth, 2 = cloud (d1/neon).
  pure val ORIGINS = Set(0, 1, 2)
  pure val IDS = Set(1, 2)
  pure val CONTENTS = Set("x", "y")

  // held: origin -> id -> content ("" = absent)
  var held: int -> (int -> str)

  pure def has(h: int -> (int -> str), o: int, i: int): bool = h.get(o).get(i) != ""

  // An id held by a higher-priority origin hides that id in lower ones.
  pure def hidden(h: int -> (int -> str), o: int, i: int): bool =
    ORIGINS.exists(p => p < o and has(h, p, i))

  pure def members(h: int -> (int -> str), c: str): Set[(int, int)] =
    tuples(ORIGINS, IDS).filter(m => has(h, m._1, m._2) and h.get(m._1).get(m._2) == c)

  // The visible entry for content c: the highest-priority unhidden member,
  // ties broken by id (capture time in the implementation).
  pure def winner(h: int -> (int -> str), c: str): Set[(int, int)] = {
    val live = members(h, c).filter(m => not(hidden(h, m._1, m._2)))
    live.filter(m => live.forall(n =>
      m._1 < n._1 or (m._1 == n._1 and (m._2 == n._2 or m._2 < n._2))))
  }

  pure def view(h: int -> (int -> str)): Set[(int, int, str)] =
    CONTENTS.fold(Set(), (acc, c) =>
      acc.union(winner(h, c).map(m => (m._1, m._2, c))))

  // Invariant 1: visible ids are unique.
  val feed_unique_ids: bool =
    view(held).forall(e => view(held).forall(f => e._2 == f._2 implies e == f))

  // Invariant 2: visible contents are unique (dedupe by content).
  val feed_unique_contents: bool =
    view(held).forall(e => view(held).forall(f => e._3 == f._3 implies e == f))

  // Invariant 3: a local copy always wins over remote ones.
  val feed_local_wins: bool =
    view(held).forall(e => (has(held, 0, e._2) and held.get(0).get(e._2) == e._3)
      implies e._1 == 0)

  // Invariant 4: nothing an unhidden source holds is lost from the view.
  val feed_no_loss: bool =
    tuples(ORIGINS, IDS).forall(m =>
      (has(held, m._1, m._2) and not(hidden(held, m._1, m._2))) implies
        view(held).exists(e => e._3 == held.get(m._1).get(m._2)))

  // ---------------------------------------------------------------------
  // Quick paste (items 5 and 6).

  var history_size: int        // clips available locally (0..6)
  var armed: bool              // a fresh arrival is waiting
  var is_open: bool
  var offered: int             // items in the open panel
  var selected: int
  var arrivals: int            // fresh arrivals so far
  var surprise_opens: int      // opens that consumed an arrival

  // Invariant: never more surprises than arrivals; each consumed once.
  val quick_surprise_once: bool = surprise_opens <= arrivals
  // Invariant: the panel never opens empty and offers at most five.
  val quick_bounded: bool =
    is_open implies (offered >= 1 and offered <= 5 and offered <= history_size)
  // Invariant: the selection is always one of the offered items.
  val quick_selection_valid: bool = is_open implies (selected >= 0 and selected < offered)
  // Invariant: while armed there is an arrival not yet consumed. (A clip
  // arriving while the panel is open stays armed for the next paste: the
  // open panel is a snapshot that does not include it.)
  val quick_armed_has_arrival: bool = armed implies arrivals > surprise_opens

  // ---------------------------------------------------------------------
  // Retention: four items, retired one at a time.

  // Per item: present, pinned, large, backed up to D1, backed up to Neon.
  type Item = { present: bool, pinned: bool, large: bool, d1: bool, neon: bool }
  pure val SLOTS = Set(0, 1, 2, 3)
  pure val ITEM_SIZE_SMALL = 1
  pure val ITEM_SIZE_LARGE = 3
  pure val SOFT_LIMIT = 6
  pure val HARD_LIMIT = 8
  pure val MAX_ITEMS = 3

  var items: int -> Item
  var last_retired: int        // -1 = none this step
  var last_reason: str

  pure def itemSize(it: Item): int = if (it.large) ITEM_SIZE_LARGE else ITEM_SIZE_SMALL
  pure def used(m: int -> Item): int =
    SLOTS.fold(0, (s, k) => if (m.get(k).present) s + itemSize(m.get(k)) else s)
  pure def unpinned_count(m: int -> Item): int =
    SLOTS.fold(0, (s, k) => if (m.get(k).present and not(m.get(k).pinned)) s + 1 else s)
  pure def backed_up(it: Item): bool = it.d1 and it.neon

  // Invariant: pinned items are never retired.
  val retention_never_pinned: bool =
    last_retired >= 0 implies not(items.get(last_retired).pinned)
  // Invariant: below the hard limit, only backed-up items retire early, and
  // large items only when backed up to both D1 and Neon.
  val retention_safe_reason: bool =
    last_retired < 0 or last_reason == "count_cap" or last_reason == "hard_limit_unsynced"
      or backed_up(items.get(last_retired))

  val clip_history_safety: bool = and {
    feed_unique_ids, feed_unique_contents, feed_local_wins, feed_no_loss,
    quick_surprise_once, quick_bounded, quick_selection_valid, quick_armed_has_arrival,
    retention_never_pinned, retention_safe_reason,
  }

  // ---------------------------------------------------------------------
  // Transitions.

  action init = all {
    held' = ORIGINS.mapBy(o => IDS.mapBy(i => "")),
    history_size' = 0,
    armed' = false,
    is_open' = false,
    offered' = 0,
    selected' = 0,
    arrivals' = 0,
    surprise_opens' = 0,
    items' = SLOTS.mapBy(k => { present: false, pinned: false, large: false, d1: false, neon: false }),
    last_retired' = -1,
    last_reason' = "",
  }

  action quick_unchanged = all {
    history_size' = history_size, armed' = armed, is_open' = is_open,
    offered' = offered, selected' = selected, arrivals' = arrivals,
    surprise_opens' = surprise_opens,
  }
  action retention_unchanged = all {
    items' = items, last_retired' = -1, last_reason' = "",
  }

  action feed_upsert(o: int, i: int, c: str): bool = all {
    held' = held.set(o, held.get(o).set(i, c)),
    quick_unchanged, retention_unchanged,
  }
  action feed_remove(o: int, i: int): bool = all {
    held' = held.set(o, held.get(o).set(i, "")),
    quick_unchanged, retention_unchanged,
  }

  action local_copy = all {
    not(is_open),
    history_size' = history_size + 1,
    armed' = false,                     // a local copy cancels the surprise
    is_open' = false, offered' = 0, selected' = 0,
    arrivals' = arrivals, surprise_opens' = surprise_opens,
    held' = held, retention_unchanged,
  }
  action fresh_arrival = all {
    history_size' = history_size + 1,
    armed' = true,
    arrivals' = arrivals + 1,
    is_open' = is_open, offered' = offered, selected' = selected,
    surprise_opens' = surprise_opens,
    held' = held, retention_unchanged,
  }
  action open_panel = all {
    not(is_open), history_size > 0,
    is_open' = true,
    offered' = if (history_size < 5) history_size else 5,
    selected' = 0,
    armed' = false,
    surprise_opens' = if (armed) surprise_opens + 1 else surprise_opens,
    history_size' = history_size, arrivals' = arrivals,
    held' = held, retention_unchanged,
  }
  action move_selection(delta: int): bool = all {
    is_open,
    selected' = (selected + delta + offered) % offered,
    is_open' = true, offered' = offered, armed' = armed,
    history_size' = history_size, arrivals' = arrivals,
    surprise_opens' = surprise_opens,
    held' = held, retention_unchanged,
  }
  action close_panel = all {
    is_open,
    is_open' = false, offered' = 0, selected' = 0, armed' = armed,
    history_size' = history_size, arrivals' = arrivals,
    surprise_opens' = surprise_opens,
    held' = held, retention_unchanged,
  }

  action add_item(k: int, pinned: bool, large: bool): bool = all {
    not(items.get(k).present),
    items' = items.set(k, { present: true, pinned: pinned, large: large, d1: false, neon: false }),
    last_retired' = -1, last_reason' = "",
    held' = held, quick_unchanged,
  }
  action back_up(k: int, toD1: bool): bool = all {
    items.get(k).present,
    items' = items.set(k, if (toD1) { ...items.get(k), d1: true } else { ...items.get(k), neon: true }),
    last_retired' = -1, last_reason' = "",
    held' = held, quick_unchanged,
  }
  // One retirement per step, chosen by the planner's rules.
  action retire(k: int, reason: str): bool = all {
    val it = items.get(k)
    all {
      it.present, not(it.pinned),
      or {
        reason == "count_cap" and unpinned_count(items) > MAX_ITEMS,
        reason == "soft_limit_backed_up" and used(items) > SOFT_LIMIT and backed_up(it),
        reason == "large_backed_up" and it.large and backed_up(it),
        reason == "hard_limit_unsynced" and used(items) > HARD_LIMIT,
      },
      items' = items.set(k, { ...it, present: false }),
      last_retired' = k,
      last_reason' = reason,
      held' = held, quick_unchanged,
    }
  }

  action step = any {
    nondet o = ORIGINS.oneOf()
    nondet i = IDS.oneOf()
    nondet c = CONTENTS.oneOf()
    any { feed_upsert(o, i, c), feed_remove(o, i) },
    local_copy,
    fresh_arrival,
    open_panel,
    move_selection(1),
    move_selection(-1),
    close_panel,
    nondet k = SLOTS.oneOf()
    nondet p = Bool.oneOf()
    nondet l = Bool.oneOf()
    nondet d = Bool.oneOf()
    nondet r = Set("count_cap", "soft_limit_backed_up", "large_backed_up", "hard_limit_unsynced").oneOf()
    any { add_item(k, p, l), back_up(k, d), retire(k, r) },
  }

  // Witnesses (expected reachable; checked as violations by the runner).
  val surprise_consumed_reached: bool = not(surprise_opens > 0)
  val large_retired_reached: bool = not(last_reason == "large_backed_up")
  val remote_visible_reached: bool = not(view(held).exists(e => e._1 > 0))
}
