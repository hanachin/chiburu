---------------------------- MODULE NativeWitFrames ----------------------------
EXTENDS Naturals, Sequences, TLC
CONSTANT Fault
VARIABLES parts, limit, cursor, size, phase, wire, reply

Pieces == {[bytes |-> n, id |-> name] : n \in 0..4, name \in {"a", "b"}}
Inputs == UNION { [1..n -> Pieces] : n \in 0..3 }
Replies == [status: 0..2, ptr: 0..8, len: 0..5]

RECURSIVE Size(_)
Size(values) == IF Len(values) = 0 THEN 0
                ELSE values[1].bytes + Size(SubSeq(values, 2, Len(values)))

Init ==
    /\ parts \in Inputs
    /\ limit \in 2..7
    /\ reply \in Replies
    /\ cursor = 1
    /\ size = 2
    /\ phase = "measure"
    /\ wire = <<>>

Bounds == reply.status <= 1 /\ reply.len <= 4 /\ reply.ptr + reply.len <= 8
Check == reply.status <= 1 /\ reply.len <= 4
         /\ (Fault = "ignore-pointer" \/ reply.ptr + reply.len <= 8)

Measure ==
    IF cursor > Len(parts) THEN
        /\ phase' = "encode"
        /\ UNCHANGED <<cursor, size, wire>>
    ELSE IF Fault # "ignore-limit" /\ parts[cursor].bytes > limit - size THEN
        /\ phase' = "reject"
        /\ UNCHANGED <<cursor, size, wire>>
    ELSE
        /\ cursor' = cursor + 1
        /\ size' = size + parts[cursor].bytes
        /\ UNCHANGED <<phase, wire>>

Encode ==
    /\ phase' = "done"
    /\ wire' = IF Fault = "swap" /\ Len(parts) >= 2
               THEN <<parts[2], parts[1]>> \o SubSeq(parts, 3, Len(parts))
               ELSE parts
    /\ UNCHANGED <<cursor, size>>

Next ==
    /\ UNCHANGED <<parts, limit, reply>>
    /\ CASE phase = "measure" -> Measure
         [] phase = "encode" -> Encode
         [] OTHER -> UNCHANGED <<cursor, size, phase, wire>>

Spec == Init /\ [][Next]_<<parts, limit, cursor, size, phase, wire, reply>>
Agreement ==
    /\ Check = Bounds
    /\ IF phase = "done" THEN wire = parts /\ size = 2 + Size(parts) /\ size <= limit
       ELSE wire = <<>>
    /\ phase = "reject" => 2 + Size(parts) > limit
=============================================================================
