---- MODULE NativeCapturedReader ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES env, receiver, getter, zeroArgs, before, seen, phase
Vars == <<env, receiver, getter, zeroArgs, before, seen, phase>>

Init == /\ env \in [{1, 2} -> 0..1] /\ receiver \in {1, 2}
        /\ getter \in BOOLEAN /\ zeroArgs \in BOOLEAN
        /\ before = env /\ seen = <<>> /\ phase = 0
ArityError == 2
OverrideResult == 3
Normal(e) == IF ~zeroArgs THEN ArityError ELSE IF getter THEN e[receiver] ELSE OverrideResult
Read(e) == IF (zeroArgs \/ Fault = "ignore-arity") /\ (getter \/ Fault = "skip-lookup")
           THEN IF Fault = "stale-cell" THEN before[receiver]
                ELSE IF Fault = "same-body" THEN e[1] ELSE e[receiver]
           ELSE Normal(e)
First == /\ phase = 0 /\ seen' = <<Read(env)>> /\ phase' = 1
         /\ UNCHANGED <<env, receiver, getter, zeroArgs, before>>
Write == /\ phase = 1 /\ env' = [env EXCEPT ![receiver] = 1 - @] /\ phase' = 2
         /\ UNCHANGED <<receiver, getter, zeroArgs, before, seen>>
Second == /\ phase = 2 /\ seen' = Append(seen, Read(env)) /\ phase' = 3
          /\ UNCHANGED <<env, receiver, getter, zeroArgs, before>>
Next == First \/ Write \/ Second \/ (phase = 3 /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase = 3 => seen = <<Normal(before), Normal(env)>>
EventuallyDone == <>(phase = 3)
====
