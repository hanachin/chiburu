---- MODULE NativeExceptionCause ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES active, explicit, supplied, stage, cause, first
Vars == <<active, explicit, supplied, stage, cause, first>>

Causes == 0..2
Init ==
    /\ active \in Causes /\ explicit \in BOOLEAN /\ supplied \in Causes
    /\ stage = 0 /\ cause = 0 /\ first = 0
Raise ==
    /\ stage = 0 /\ stage' = 1
    /\ first' = IF explicit THEN supplied ELSE active
    /\ cause' = IF explicit /\ Fault # "ignore-explicit" THEN supplied ELSE active
    /\ UNCHANGED <<active, explicit, supplied>>
Resume ==
    /\ stage = 1 /\ stage' = 2 /\ active' \in Causes
    /\ cause' = IF Fault = "rebind-during-unwind" THEN active' ELSE cause
    /\ UNCHANGED <<explicit, supplied, first>>
Done == /\ stage = 2 /\ UNCHANGED Vars
Spec == Init /\ [][Raise \/ Resume \/ Done]_Vars /\ WF_Vars(Raise) /\ WF_Vars(Resume)
Parity == stage = 0 \/ cause = first
EventuallyDone == <>(stage = 2)
====
