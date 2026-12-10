---- MODULE NativeBlockBoundary ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES incoming, operation, phase, formal, provisional, rejected, events, result, caller, outlined
Vars == <<incoming,operation,phase,formal,provisional,rejected,events,result,caller,outlined>>
Present == incoming # "absent"
Eligible == incoming \in {"absent","local","forwarded"}
Safe == operation \in {"presence","forward"}
ReferenceEvents == IF operation="host-invoke" THEN <<"host","callback">>
                   ELSE IF operation="invoke" THEN <<"callback">> ELSE <<>>
ReferenceCaller == IF operation \in {"invoke","host-invoke","write"} THEN 1 ELSE 0
ReferenceResult == IF Safe THEN IF Present THEN 1 ELSE 0 ELSE 2
Init ==
 /\ incoming \in {"absent","local","forwarded","saved"}
 /\ operation \in {"presence","forward","invoke","inspect","escape","write","host-invoke"}
 /\ phase=0 /\ formal="unset" /\ provisional = <<>> /\ rejected=FALSE
 /\ events = <<>> /\ result=-1 /\ caller=0 /\ outlined=FALSE
Prepare ==
 /\ phase=0 /\ phase'=1
 /\ formal'=IF Eligible THEN IF Present THEN "opaque" ELSE "nil" ELSE "declined"
 /\ rejected'=~Eligible
 /\ UNCHANGED <<incoming,operation,provisional,events,result,caller,outlined>>
Probe ==
 /\ phase=1 /\ phase'=2
 /\ provisional'=IF Eligible /\ operation="host-invoke" THEN <<"host">> ELSE <<>>
 /\ rejected'=(rejected \/ (~Safe /\ Fault#"accept-escape"))
 /\ UNCHANGED <<incoming,operation,formal,events,result,caller,outlined>>
Resolve ==
 /\ phase=2 /\ phase'=3
 /\ outlined'=~rejected
 /\ events'=IF rejected THEN (IF Fault="keep-probe" THEN provisional ELSE <<>>) \o ReferenceEvents ELSE provisional
 /\ result'=IF rejected THEN ReferenceResult ELSE IF Safe THEN IF formal="opaque" THEN 1 ELSE 0 ELSE -2
 /\ caller'=IF rejected THEN ReferenceCaller ELSE 0
 /\ UNCHANGED <<incoming,operation,formal,provisional,rejected>>
Spec == Init /\ [][Prepare \/ Probe \/ Resolve \/ (phase=3 /\ UNCHANGED Vars)]_Vars
 /\ WF_Vars(Prepare) /\ WF_Vars(Probe) /\ WF_Vars(Resolve)
Parity == phase=3 =>
 /\ result=ReferenceResult /\ caller=ReferenceCaller /\ events=ReferenceEvents
 /\ (outlined => Eligible /\ Safe)
EventuallyDone == <>(phase=3)
====
