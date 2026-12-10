---- MODULE NativeSealedAnalysis ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES input, template, evidence, published, replayed
Vars == <<input, template, evidence, published, replayed>>

Init ==
    /\ input \in 0..2 /\ template = 3
    /\ evidence = <<>> /\ published = FALSE /\ replayed = <<>>
Publish ==
    /\ ~published
    /\ template' = input
    /\ evidence' = <<input, input>>
    /\ published' = TRUE
    /\ UNCHANGED <<input, replayed>>
Edit ==
    /\ published /\ replayed = <<>>
    /\ input' \in 0..2
    /\ UNCHANGED <<template, evidence, published, replayed>>
Replay ==
    /\ published /\ replayed = <<>>
    /\ replayed' = <<IF Fault = "use-edited-input" THEN input ELSE template,
                      IF Fault = "reuse-loop-id" THEN template ELSE template + 3,
                      IF Fault = "drop-duplicate" THEN <<template>> ELSE evidence>>
    /\ UNCHANGED <<input, template, evidence, published>>
Done == /\ replayed # <<>> /\ UNCHANGED Vars
Spec == Init /\ [][Publish \/ Edit \/ Replay \/ Done]_Vars
        /\ WF_Vars(Publish) /\ WF_Vars(Replay)
Parity == replayed = <<>> \/ replayed = <<template, template + 3, <<template, template>>>>
EventuallyDone == <>(replayed # <<>>)
====
