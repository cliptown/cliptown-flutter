; MODEL_ONLY: logical UTF-8 byte admission, as in SqliteClipRepository #53.
; Serialized write transaction, exact nonnegative byte sums, disjoint row plan.
; Not a physical disk cap, SQL refinement, or permission to delete history.
(set-logic QF_LIA)
(declare-const untouched Int)
(declare-const removed Int)
(declare-const added Int)
(declare-const limit Int)
(declare-const concurrent_growth Int)
(define-fun before () Int (+ untouched removed))
(define-fun after () Int (+ untouched added))
(define-fun delta_after () Int (+ (- before removed) added))
(define-fun valid () Bool (and (>= untouched 0) (>= removed 0) (>= added 0) (> limit 0)))
(define-fun admit () Bool (or (<= delta_after limit) (<= delta_after before)))
; Exact partition/delta equivalence and nonnegative resulting accounting.
(push) (assert valid) (assert (distinct after delta_after)) (check-sat) (pop)
(push) (assert valid) (assert (< delta_after 0)) (check-sat) (pop)
; Below-budget histories remain within budget. Over-budget histories cannot grow.
(push) (assert valid) (assert admit) (assert (<= before limit)) (assert (> after limit)) (check-sat) (pop)
(push) (assert valid) (assert admit) (assert (> before limit)) (assert (> after before)) (check-sat) (pop)
; Every nonincreasing update is admitted; refusal implies actual growth beyond cap.
(push) (assert valid) (assert (<= after before)) (assert (not admit)) (check-sat) (pop)
(push) (assert valid) (assert (not admit)) (assert (or (<= after limit) (<= after before))) (check-sat) (pop)
; Feasible growth to exact limit and shrink that remains above limit.
(push) (assert valid) (assert admit) (assert (< before after)) (assert (= after limit)) (check-sat) (pop)
(push) (assert valid) (assert admit) (assert (> after limit)) (assert (< after before)) (check-sat) (pop)
; Weakened guard: a stale preview can admit growth after another writer consumes headroom.
(push) (assert valid) (assert (<= before limit)) (assert (< before after)) (assert admit)
 (assert (> concurrent_growth 0)) (assert (<= (+ before concurrent_growth) limit))
 (assert (> (+ after concurrent_growth) limit)) (check-sat) (pop)
; Weakened guard: admitting on removed bytes alone overlooks inserted growth.
(push) (assert valid) (assert (<= (- before removed) limit)) (assert (not admit)) (check-sat) (pop)
