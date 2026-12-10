---- MODULE NativeTransfers ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES tag, catches, payload, known, phase, status, carried, result, handled, trace
Vars == <<tag,catches,payload,known,phase,status,carried,result,handled,trace>>
Tags == {"a","b"}
Match == IF catches[2] = tag THEN 2 ELSE IF catches[1] = tag THEN 1 ELSE 0
Admitted == known /\ Match # 0
Init ==
    /\ tag \in Tags /\ catches \in [1..2 -> Tags] /\ payload \in 0..2 /\ known \in BOOLEAN
    /\ phase = 0 /\ status = 0 /\ carried = -1 /\ result = -1 /\ handled = 0
    /\ trace = <<>>
LeaveRegion ==
    /\ phase = 0 /\ phase' = 1
    /\ status' = IF Admitted THEN 2 ELSE 0
    /\ carried' = IF Admitted /\ Fault # "drop-payload" THEN payload ELSE -1
    /\ trace' = IF Admitted /\ Fault # "skip-inner-ensure" THEN <<"inside">> ELSE <<>>
    /\ UNCHANGED <<tag,catches,payload,known,result,handled>>
Resume ==
    /\ phase = 1 /\ phase' = 2
    /\ handled' = IF status = 2 THEN IF Fault = "rescue-throw" THEN 3 ELSE Match ELSE 0
    /\ result' = carried
    /\ trace' = IF status = 2 THEN Append(trace,"outside") ELSE trace
    /\ UNCHANGED <<tag,catches,payload,known,status,carried>>
Spec == Init /\ [][LeaveRegion \/ Resume \/ (phase = 2 /\ UNCHANGED Vars)]_Vars
    /\ WF_Vars(LeaveRegion) /\ WF_Vars(Resume)
Parity == phase = 2 =>
    IF Admitted THEN status = 2 /\ result = payload /\ handled = Match /\ trace = <<"inside","outside">>
    ELSE status = 0 /\ handled = 0 /\ trace = <<>>
EventuallyDone == <>(phase = 2)
====
