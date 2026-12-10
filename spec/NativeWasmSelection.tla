---- MODULE NativeWasmSelection ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES input, phase, generated, assembled, selected
Vars == <<input, phase, generated, assembled, selected>>

Cutoff == 256 * 1024
RawSizes == {Cutoff - 1, Cutoff, Cutoff + 1}
\* Profile 1 is the required default. An invalid alternate is excluded.
Profiles == [valid: BOOLEAN, binaryen: 2..4, final: 1..3]
Inputs == [largeText: BOOLEAN, raw: RawSizes, saving: BOOLEAN,
           trials: [1..2 -> Profiles]]
ShouldGenerate(i) == i.largeText \/ i.raw > Cutoff
Reference(i) ==
    IF ~i.trials[1].valid THEN 0
    ELSE IF i.trials[2].valid /\ i.trials[2].final < i.trials[1].final THEN 2 ELSE 1

Init == /\ input \in Inputs /\ phase = "assemble"
        /\ generated = FALSE /\ assembled = input.raw /\ selected = 0

Assemble ==
    /\ phase = "assemble" /\ phase' = "select"
    /\ generated' = (input.largeText \/ (Fault # "text-only" /\ input.raw > Cutoff)
                                       \/ (Fault = "include-cutoff" /\ input.raw = Cutoff))
    /\ assembled' =
        IF ~generated' THEN input.raw
        ELSE IF input.saving THEN input.raw - 1
        ELSE IF Fault = "keep-growth" THEN input.raw + 1 ELSE input.raw
    /\ UNCHANGED <<input, selected>>

Measure(profile) == IF Fault = "rank-before-compaction" THEN profile.binaryen ELSE profile.final
Choose ==
    /\ phase = "select" /\ phase' = "done"
    /\ selected' =
        IF ~input.trials[1].valid /\ Fault # "ignore-default-failure" THEN 0
        ELSE IF (input.trials[2].valid \/ Fault = "allow-invalid")
                 /\ (Measure(input.trials[2]) < Measure(input.trials[1])
                     \/ (Fault = "unstable-tie"
                         /\ Measure(input.trials[2]) = Measure(input.trials[1])))
             THEN 2 ELSE 1
    /\ UNCHANGED <<input, generated, assembled>>

Next == Assemble \/ Choose \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity ==
    /\ (phase # "assemble" =>
        /\ generated = ShouldGenerate(input)
        /\ assembled = (IF ShouldGenerate(input) /\ input.saving THEN input.raw - 1 ELSE input.raw))
    /\ (phase = "done" => selected = Reference(input))
EventuallyDone == <>(phase = "done")
====
