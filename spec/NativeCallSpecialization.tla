---- MODULE NativeCallSpecialization ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES arguments, known, initial, outputs, writes
Vars == <<arguments, known, initial, outputs, writes>>

Inputs == [1..2 -> 0..3]
Init ==
    /\ arguments \in Inputs
    /\ known \in [1..2 -> BOOLEAN]
    /\ initial \in 0..3
    /\ outputs = <<>>
    /\ writes = <<>>

\* Both calls use the same typed body. Each branch writes through the
\* original Hash identity, which can also be read by the caller.
SelectArm(value) == value < 2
WriteValue(value, old, arm) == IF arm THEN old + 1 ELSE value

ExpectedWrites ==
    LET first == WriteValue(arguments[1], initial, SelectArm(arguments[1]))
        second == WriteValue(arguments[2], first, SelectArm(arguments[2]))
    IN <<first, second>>

Step ==
    LET i == Len(outputs) + 1
        old == IF i = 1 THEN initial ELSE outputs[1]
        guard ==
            IF Fault = "reuse-other-call" /\ known[i]
            THEN SelectArm(arguments[3 - i])
            ELSE IF Fault = "assume-unknown" /\ ~known[i]
                 THEN TRUE
                 ELSE SelectArm(arguments[i])
        next == WriteValue(arguments[i], old, guard)
    IN /\ i \in 1..2
       /\ outputs' = Append(outputs, next)
       /\ writes' = IF Fault = "drop-write" /\ known[i] THEN writes ELSE Append(writes, next)
       /\ UNCHANGED <<arguments, known, initial>>

Done == /\ Len(outputs) = 2 /\ UNCHANGED Vars
Spec == Init /\ [][Step \/ Done]_Vars /\ WF_Vars(Step)
Parity ==
    /\ outputs = SubSeq(ExpectedWrites, 1, Len(outputs))
    /\ writes = outputs
EventuallyDone == <>(Len(outputs) = 2)
====
