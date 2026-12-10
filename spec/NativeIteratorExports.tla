---- MODULE NativeIteratorExports ----
EXTENDS Sequences, Naturals
CONSTANT Fault
VARIABLES input, phase, promoted, slots, result
Vars == <<input, phase, promoted, slots, result>>

Arrays == {<<>>, <<1>>, <<1, 1>>, <<1, 2>>}
TraceInputs == [exit: {"raise"}, prefix: {<<"callback">>, <<"callback", "callee">>},
                suffix: {<<>>, <<"caller">>}, message: 1..2]
ArrayInputs == [exit: {"return"}, items: Arrays, localFresh: BOOLEAN, expressionFresh: BOOLEAN,
                escaped: BOOLEAN, localFrozen: BOOLEAN, backingFrozen: BOOLEAN,
                denseCollector: BOOLEAN, knownRegion: BOOLEAN]
CanPromote(i) == /\ i.localFresh /\ i.expressionFresh /\ ~i.escaped
                 /\ ~i.localFrozen /\ ~i.backingFrozen
                 /\ i.denseCollector /\ i.knownRegion
Reference(i) == IF i.exit = "raise" THEN <<i.message, i.prefix \o i.suffix>>
                ELSE i.items

Init == /\ input \in TraceInputs \cup ArrayInputs /\ phase = "inside"
        /\ promoted = FALSE /\ slots = <<"empty", <<>> >> /\ result = <<>>

Capture ==
    /\ phase = "inside" /\ phase' = "outside"
    /\ IF input.exit = "raise" THEN
          /\ promoted' = FALSE
          /\ slots' = CASE Fault = "capture-outside" -> <<input.message, <<"expired">> >>
                        [] Fault = "overwrite-message" -> <<0, input.prefix>>
                        [] OTHER -> <<input.message, input.prefix>>
       ELSE
          /\ promoted' = /\ input.localFresh /\ input.expressionFresh
                          /\ (~input.escaped \/ Fault = "promote-escaped")
                          /\ ~input.localFrozen
                          /\ (~input.backingFrozen \/ Fault = "promote-frozen")
                          /\ input.denseCollector /\ input.knownRegion
          /\ slots' = IF promoted' /\ Fault = "copy-items"
                       THEN <<"array", [n \in 1..Len(input.items) |-> input.items[n] + 2]>>
                       ELSE <<"array", input.items>>
    /\ UNCHANGED <<input, result>>

Resume ==
    /\ phase = "outside" /\ phase' = "done"
    /\ result' =
           IF input.exit = "return" THEN slots[2]
           ELSE <<slots[1], IF Fault = "reverse-trace" THEN input.suffix \o slots[2]
                            ELSE slots[2] \o input.suffix>>
    /\ UNCHANGED <<input, slots, promoted>>

Next == Capture \/ Resume \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ (promoted => input.exit = "return" /\ CanPromote(input))
          /\ (phase = "done" => result = Reference(input))
EventuallyDone == <>(phase = "done")
====
