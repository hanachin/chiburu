---- MODULE NativeSavedArgument ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES frozen, singleton, initial, current, touched, cached, reused, result, phase
Vars == <<frozen,singleton,initial,current,touched,cached,reused,result,phase>>
Qualified == frozen /\ ~singleton
Init ==
 /\ frozen \in BOOLEAN /\ singleton \in BOOLEAN /\ initial \in {0,1}
 /\ current = initial /\ touched = {} /\ cached = -1
 /\ reused = FALSE /\ result = -1 /\ phase = 0
Publish ==
 /\ phase=0
 /\ cached' = IF (Qualified \/ Fault="mutable-child") THEN initial ELSE -1
 /\ phase'=1 /\ UNCHANGED <<frozen,singleton,initial,current,touched,reused,result>>
Write ==
 /\ phase=1 /\ phase'=2
 /\ (\/ /\ current'=1-current /\ touched'={0}
      \/ /\ ~frozen /\ current'=1-current /\ touched'={1}
      \/ /\ UNCHANGED <<current,touched>>)
 /\ UNCHANGED <<frozen,singleton,initial,cached,reused,result>>
Read ==
 /\ phase=2 /\ phase'=3
 /\ reused' = (cached#-1 /\ (touched={} \/ Fault="ignore-overlay"))
 /\ result' = IF reused' THEN cached ELSE current
 /\ UNCHANGED <<frozen,singleton,initial,current,touched,cached>>
Spec == Init /\ [][Publish \/ Write \/ Read \/ (phase=3 /\ UNCHANGED Vars)]_Vars
 /\ WF_Vars(Publish) /\ WF_Vars(Write) /\ WF_Vars(Read)
Parity == /\ (cached#-1 => Qualified)
 /\ (phase=3 => result=current)
EventuallyDone == <>(phase=3)
====
