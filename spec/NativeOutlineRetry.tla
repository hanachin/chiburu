---- MODULE NativeOutlineRetry ----
EXTENDS Naturals, FiniteSets, Sequences
CONSTANT Fault

\* A context represents the call site, chosen callee and representation.
\* The budget applies to optional analysis probes, never to Ruby execution.
Threshold == 8
Reasons == {"source-refusal", "return-identity", "abrupt-block", "single-return"}
Test(site, body, mode, n, reason, value) ==
    [site |-> site, body |-> body, mode |-> mode, cost |-> n, reason |-> reason, value |-> value]
Cases == <<Test(1, "first", "compact", 3, "source-refusal", 10),
           Test(2, "first", "compact", 5, "source-refusal", 20),
           Test(1, "first", "compact", 4, "return-identity", 11),
           Test(1, "first", "compact", 3, "source-refusal", 12),
           Test(1, "first", "compact", 2, "source-refusal", 13),
           Test(1, "first", "shared", 5, "source-refusal", 14),
           Test(1, "second", "compact", 5, "source-refusal", 15),
           Test(1, "first", "compact", 8, "success", 16),
           Test(1, "first", "shared", 7, "binding-shape", 17),
           Test(2, "first", "compact", 5, "source-refusal", 21),
           Test(1, "first", "shared", 3, "source-refusal", 18),
           Test(1, "first", "shared", 0, "source-refusal", 19),
           Test(3, "first", "compact", 8, "single-return", 30),
           Test(3, "first", "compact", 1, "source-refusal", 31),
           Test(4, "first", "compact", 8, "success", 40),
           Test(4, "first", "compact", 1, "source-refusal", 41)>>

Context(row) == <<row.site, row.body, row.mode>>
Contexts == {Context(Cases[i]) : i \in 1..Len(Cases)}
CostKeys == Contexts \X Reasons
ProbeContext(row) == IF Fault = "site-only" THEN <<row.site, "first", "compact">> ELSE Context(row)
ProbeReason(row) == IF Fault = "merge-reasons" \/ row.reason = "success" THEN "source-refusal"
                    ELSE row.reason

VARIABLES cursor, cost, declined, probes, outcomes, work
vars == <<cursor, cost, declined, probes, outcomes, work>>
Init == /\ cursor = 1 /\ cost = [key \in CostKeys |-> 0] /\ declined = {}
        /\ probes = <<>> /\ outcomes = <<>> /\ work = 0

RECURSIVE FailedWork(_, _, _)
FailedWork(context, reason, n) ==
    IF n = 0 THEN 0
    ELSE LET row == Cases[n]
         IN FailedWork(context, reason, n - 1)
            + (IF context = Context(row) /\ reason = row.reason THEN row.cost ELSE 0)

ReferenceProbe(i) ==
    \A reason \in Reasons : FailedWork(Context(Cases[i]), reason, i - 1) < Threshold
ReferenceResult(i) == <<Cases[i].value, IF Cases[i].value % 2 = 0 THEN "write" ELSE "read">>

Process ==
    /\ cursor <= Len(Cases)
    /\ LET row == Cases[cursor]
           context == ProbeContext(row)
           probe == context \notin declined
           recordFailure == row.reason \in Reasons \/ (Fault = "count-success" /\ row.reason = "success")
           key == <<context, ProbeReason(row)>>
           total == IF recordFailure
                    THEN row.cost + (IF Fault = "forget-previous-cost" THEN 0 ELSE cost[key])
                    ELSE 0
       IN /\ declined' = IF probe /\ recordFailure /\ total >= Threshold
                         THEN declined \cup {context} ELSE declined
          /\ cost' = IF probe /\ recordFailure /\ total < Threshold
                     THEN [cost EXCEPT ![key] = total] ELSE cost
          /\ work' = work + (IF probe THEN row.cost ELSE 0)
          /\ probes' = Append(probes, probe)
          /\ outcomes' = Append(outcomes,
                 IF ~probe /\ Fault = "replay-old-value" THEN outcomes[cursor - 1] ELSE ReferenceResult(cursor))
    /\ cursor' = cursor + 1

Next == Process \/ (cursor > Len(Cases) /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

ProbeParity == probes = [i \in 1..(cursor - 1) |-> ReferenceProbe(i)]
ResultParity == outcomes = [i \in 1..(cursor - 1) |-> ReferenceResult(i)]
RECURSIVE ReferenceWork(_)
ReferenceWork(n) == IF n = 0 THEN 0 ELSE ReferenceWork(n - 1)
                    + (IF ReferenceProbe(n) THEN Cases[n].cost ELSE 0)
Accounting == work = ReferenceWork(cursor - 1)
EventuallyDone == <>(cursor > Len(Cases))
====
