----------------------- MODULE NativeFirstSubstitution -----------------------
EXTENDS Naturals, Sequences
CONSTANT Bug
VARIABLES input, bang, frozen, at, result, alias, span, raised, done
vars == <<input, bang, frozen, at, result, alias, span, raised, done>>
Init == /\ input \in UNION {[1..n -> {10, 47, 65, 255}] : n \in 0..4}
        /\ bang \in BOOLEAN /\ frozen \in BOOLEAN
        /\ at = 1 /\ result = <<>> /\ alias = input /\ span = <<>>
        /\ raised = FALSE /\ done = FALSE
AtLineStart(i) == IF i = 1 THEN TRUE ELSE input[i-1] = 10
Matches(i) == input[i] = 47 /\ AtLineStart(i)
Replaced(i) == SubSeq(input, 1, i-1) \o <<37, 50>> \o SubSeq(input, i+1, Len(input))
Step ==
  /\ ~done
  /\ UNCHANGED <<input, bang, frozen>>
  /\ IF bang /\ frozen /\ Bug # "ignore-frozen"
     THEN /\ raised' = TRUE /\ done' = TRUE /\ UNCHANGED <<at, result, alias, span>>
     ELSE IF at > Len(input)
          THEN /\ done' = TRUE /\ result' = IF bang THEN <<>> ELSE input
               /\ UNCHANGED <<at, alias, span, raised>>
          ELSE IF Matches(at) /\ (Bug # "skip-next-line" \/ at = 1)
               THEN /\ done' = TRUE /\ result' = Replaced(at) /\ span' = <<at-1, at>>
                    /\ alias' = IF bang /\ Bug # "miss-alias" THEN result' ELSE alias
                    /\ UNCHANGED <<at, raised>>
               ELSE /\ at' = at + 1 /\ UNCHANGED <<result, alias, span, raised, done>>
Spec == Init /\ [][Step \/ (done /\ UNCHANGED vars)]_vars /\ WF_vars(Step)
Positions == {i \in 1..Len(input) : Matches(i)}
First == CHOOSE i \in Positions : \A j \in Positions : i <= j
Parity == done =>
    IF bang /\ frozen
    THEN raised /\ alias = input /\ span = <<>>
    ELSE /\ ~raised
         /\ IF Positions = {}
            THEN /\ result = (IF bang THEN <<>> ELSE input)
                 /\ alias = input /\ span = <<>>
            ELSE /\ result = Replaced(First)
                 /\ alias = (IF bang THEN result ELSE input)
                 /\ span = <<First-1, First>>
EventuallyDone == <>done
=============================================================================
