---- MODULE NativeReflectionQueries ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES method, hook, query, receiver, result, calls, done
Vars == <<method,hook,query,receiver,result,calls,done>>
Methods == {"public","private","absent","undef"}
Hooks == {"none","truthy","falsey","undef"}
Queries == {"respond","include-private","defined"}
Present == method \in {"public","private"}
Accessible == method="public" \/ (method="private" /\ query="include-private")
HasHook == hook \in {"truthy","falsey"}
Expected ==
  IF query="defined"
  THEN IF receiver="raise" THEN "nil"
       ELSE IF method="public" THEN "method"
       ELSE IF ~Present /\ HasHook THEN "refuse" ELSE "nil"
  ELSE IF Accessible \/ hook="truthy" THEN "true" ELSE "false"
CallExpected == IF query#"defined" /\ ~Accessible /\ HasHook THEN 1 ELSE 0
Init == /\ method \in Methods /\ hook \in Hooks /\ query \in Queries
        /\ receiver \in {"value","raise"} /\ result="pending" /\ calls=0 /\ done=FALSE
Dispatch ==
  /\ ~done /\ done'=TRUE /\ UNCHANGED <<method,hook,query,receiver>>
  /\ result'=IF query="defined"
        THEN IF receiver="raise" THEN IF Fault="leak-receiver-error" THEN "raise" ELSE "nil"
             ELSE IF method="public" THEN "method"
             ELSE IF ~Present /\ HasHook THEN "refuse" ELSE "nil"
        ELSE IF Accessible THEN "true"
             ELSE IF hook="truthy" \/ (Fault="ignore-hook-undef" /\ hook="undef")
                  THEN "true" ELSE "false"
  /\ calls'=IF HasHook /\ ~Accessible /\ (query#"defined" \/ Fault="invoke-defined-hook") THEN 1
             ELSE IF Accessible /\ HasHook /\ Fault="call-on-hit" THEN 1 ELSE 0
Spec == Init /\ [][Dispatch \/ (done /\ UNCHANGED Vars)]_Vars /\ WF_Vars(Dispatch)
Parity == done => result=Expected /\ calls=CallExpected
EventuallyDone == <>done
====
