---- MODULE NativeAmbient ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES outer, inner, live, local, inherited, seen, phase
Vars == <<outer,inner,live,local,inherited,seen,phase>>
Caller == IF live /\ inner # 0 THEN inner ELSE outer
Active == IF local # 0 THEN local ELSE inherited
Init ==
    /\ outer \in 0..1 /\ inner \in {0,2} /\ live \in BOOLEAN
    /\ local = 0 /\ inherited = 0 /\ seen = <<>> /\ phase = 0
Bind ==
    /\ phase = 0 /\ phase' = 1
    /\ inherited' = IF Fault = "forget-caller" THEN 0 ELSE Caller
    /\ UNCHANGED <<outer,inner,live,local,seen>>
Shadow ==
    /\ phase = 1 /\ phase' = 2 /\ local' = 3
    /\ seen' = Append(seen,Active)
    /\ UNCHANGED <<outer,inner,live,inherited>>
Expire ==
    /\ phase = 2 /\ phase' = 3
    /\ seen' = Append(seen,Active)
    /\ local' = IF Fault = "keep-local" THEN local ELSE 0
    /\ UNCHANGED <<outer,inner,live,inherited>>
Return ==
    /\ phase = 3 /\ phase' = 4
    /\ seen' = Append(Append(seen,Active), IF Fault = "leak-local" THEN 3 ELSE Caller)
    /\ UNCHANGED <<outer,inner,live,inherited,local>>
Spec == Init /\ [][Bind \/ Shadow \/ Expire \/ Return \/ (phase = 4 /\ UNCHANGED Vars)]_Vars
    /\ WF_Vars(Bind) /\ WF_Vars(Shadow) /\ WF_Vars(Expire) /\ WF_Vars(Return)
Parity == phase = 4 => seen = <<Caller,3,Caller,Caller>>
EventuallyDone == <>(phase = 4)
====
