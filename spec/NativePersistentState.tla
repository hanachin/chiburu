---- MODULE NativePersistentState ----
EXTENDS Integers
CONSTANT Fault
VARIABLES shared, newValue, original, left, right, seen, phase
Vars == <<shared,newValue,original,left,right,seen,phase>>
Entry == [ivars |-> [x |-> 0, y |-> 0], env |-> "missing", value |-> 0]
Init == /\ shared \in BOOLEAN /\ newValue \in 0..1
        /\ original = Entry /\ left = Entry /\ right = Entry
        /\ seen = <<>> /\ phase = "entry"
Write ==
    /\ phase = "entry" /\ phase' = "written"
    /\ left' = [ivars |-> [x |-> newValue, y |-> 1], env |-> "nil", value |-> newValue]
    /\ right' = IF Fault = "leak-fork" THEN left' ELSE right
    /\ original' = IF Fault = "mutate-entry" THEN left' ELSE original
    /\ UNCHANGED <<shared,newValue,seen>>
Observe ==
    /\ phase = "written" /\ phase' = "done"
    /\ seen' = <<left.ivars.x, left.ivars.y,
                   IF shared /\ Fault # "copy-alias" THEN left.value ELSE 0,
                   left.env = "nil" /\ Fault # "erase-nil-binding", right.env, right.value>>
    /\ UNCHANGED <<shared,newValue,original,left,right>>
Next == Write \/ Observe \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ original = Entry /\ right = Entry
          /\ (phase = "done" => seen = <<newValue,1,IF shared THEN newValue ELSE 0,TRUE,"missing",0>>)
EventuallyDone == <>(phase = "done")
====
