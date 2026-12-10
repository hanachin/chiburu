---- MODULE NativeRackResponse ----
EXTENDS Integers, Sequences, FiniteSets

CONSTANT Fault
VARIABLES history, order, values, capacity, outcome, phase, events, header, encoded, captured

Vars == <<history, order, values, capacity, outcome, phase, events, header, encoded, captured>>
Keys == {"a", "b", "c"}
Outcomes == {"success", "validation", "header-type", "header-name", "iteration", "encoding", "cleanup"}
Projection == [i \in 1..Len(order) |-> <<order[i], values[order[i]]>>]

Init ==
  /\ history = <<>>
  /\ order = <<>>
  /\ values = [k \in Keys |-> 0]
  /\ capacity = 2
  /\ outcome \in Outcomes
  /\ phase = "validate"
  /\ events = <<>>
  /\ header = "before"
  /\ encoded = ""
  /\ captured = <<>>

Put(k, v) ==
  /\ Len(history) < 4
  /\ history' = Append(history, <<k, v>>)
  /\ values' = [values EXCEPT ![k] = v]
  /\ LET present == \E i \in 1..Len(order) : order[i] = k
         grows == ~present /\ Len(order) = capacity
     IN /\ order' = CASE present -> order
                       [] grows /\ Fault = "reorder" -> <<k>> \o order
                       [] OTHER -> Append(order, k)
        /\ capacity' = IF grows THEN 2 * capacity ELSE capacity
  /\ UNCHANGED <<outcome, phase, events, header, encoded, captured>>

Validate ==
  /\ phase = "validate"
  /\ phase' = IF outcome = "validation" THEN "close" ELSE "snapshot"
  /\ UNCHANGED <<history, order, values, capacity, outcome, events, header, encoded, captured>>

Snapshot ==
  /\ phase = "snapshot"
  /\ phase' = IF outcome = "header-type" /\ Fault # "late-validate" THEN "close" ELSE "each"
  /\ captured' = Projection
  /\ UNCHANGED <<history, order, values, capacity, outcome, events, header, encoded>>

Each ==
  /\ phase = "each"
  /\ events' = Append(events, "each")
  /\ phase' = IF outcome = "iteration" THEN "close" ELSE "encode"
  /\ UNCHANGED <<history, order, values, capacity, outcome, header, encoded, captured>>

Encode ==
  /\ phase = "encode"
  /\ events' = Append(events, "encode")
  /\ encoded' = IF outcome \in {"encoding", "header-name"} \/ Fault = "late-encode" THEN ""
                ELSE <<header, IF Fault = "live-headers" THEN Projection ELSE captured>>
  /\ phase' = "close"
  /\ UNCHANGED <<history, order, values, capacity, outcome, header, captured>>

Close ==
  /\ phase = "close"
  /\ events' = IF Fault = "drop-close" THEN events ELSE Append(events, "close")
  /\ header' = "after"
  /\ encoded' = IF Fault = "late-encode" /\ outcome = "success" THEN <<header', captured>> ELSE encoded
  /\ phase' = "done"
  /\ UNCHANGED <<history, order, values, capacity, outcome, captured>>

Next == (\E k \in Keys, v \in 1..2 : Put(k, v)) \/ Validate \/ Snapshot \/ Each \/ Encode \/ Close
Spec == Init /\ [][Next]_Vars

First(k) == CHOOSE i \in 1..Len(history) :
  history[i][1] = k /\ \A j \in 1..(i-1) : history[j][1] # k
Last(k) == CHOOSE i \in 1..Len(history) :
  history[i][1] = k /\ \A j \in (i+1)..Len(history) : history[j][1] # k
HeaderAgreement ==
  /\ Len(order) = Cardinality({history[i][1] : i \in 1..Len(history)})
  /\ \A i \in 1..Len(order) :
       /\ \E j \in 1..Len(history) : history[j][1] = order[i]
       /\ values[order[i]] = history[Last(order[i])][2]
       /\ \A j \in (i+1)..Len(order) : First(order[i]) < First(order[j])
BodyAgreement ==
  phase = "done" =>
    /\ events = CASE outcome \in {"validation", "header-type"} -> <<"close">>
                   [] outcome = "iteration" -> <<"each", "close">>
                   [] OTHER -> <<"each", "encode", "close">>
    /\ (outcome = "success" => encoded = <<"before", captured>>)
Agreement == HeaderAgreement /\ BodyAgreement
====
