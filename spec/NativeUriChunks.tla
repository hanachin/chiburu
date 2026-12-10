--------------------------- MODULE NativeUriChunks ---------------------------
EXTENDS Naturals, Sequences, FiniteSets, TLC
CONSTANT Fault
VARIABLES input, form, width, offset, output, status

Alphabet == {"%", "A", "+", "z"}
Inputs == UNION { [1..n -> Alphabet] : n \in 0..6 }

RECURSIVE Decode(_, _)
Decode(text, isForm) ==
    IF Len(text) = 0 THEN [valid |-> TRUE, bytes |-> <<>>]
    ELSE IF text[1] = "%" THEN
        IF Len(text) < 3 THEN [valid |-> FALSE, bytes |-> <<>>]
        ELSE IF text[2] # "A" \/ text[3] # "A" THEN
            [valid |-> FALSE, bytes |-> <<>>]
        ELSE LET tail == Decode(SubSeq(text, 4, Len(text)), isForm)
             IN IF tail.valid THEN [valid |-> TRUE, bytes |-> <<"byte-AA">> \o tail.bytes]
                ELSE tail
    ELSE LET tail == Decode(SubSeq(text, 2, Len(text)), isForm)
             token == IF isForm /\ text[1] = "+" THEN " " ELSE text[1]
         IN IF tail.valid THEN [valid |-> TRUE, bytes |-> <<token>> \o tail.bytes]
            ELSE tail

Init ==
    /\ input \in Inputs
    /\ form \in BOOLEAN
    /\ width \in 3..4
    /\ offset = 0
    /\ output = <<>>
    /\ status = "pending"

ChunkSize ==
    LET remaining == Len(input) - offset
        last == offset + width
    IN IF remaining <= width THEN remaining
       ELSE IF Fault = "split" THEN width
       ELSE IF input[last - 1] = "%" THEN width - 2
       ELSE IF input[last] = "%" THEN width - 1
       ELSE width

Next ==
    IF status # "pending" THEN UNCHANGED <<input, form, width, offset, output, status>>
    ELSE IF offset = Len(input) THEN
        /\ status' = "success"
        /\ UNCHANGED <<input, form, width, offset, output>>
    ELSE LET n == ChunkSize
             part == Decode(SubSeq(input, offset + 1, offset + n), form)
         IN /\ UNCHANGED <<input, form, width>>
            /\ IF part.valid THEN
                    /\ offset' = offset + n
                    /\ output' = output \o part.bytes
                    /\ status' = "pending"
                ELSE
                    /\ offset' = Len(input)
                    /\ output' = IF Fault = "keep-prefix" THEN output ELSE <<>>
                    /\ status' = "invalid"

Spec == Init /\ [][Next]_<<input, form, width, offset, output, status>>
Agreement ==
    LET expected == Decode(input, form)
    IN CASE status = "success" -> expected.valid /\ output = expected.bytes
         [] status = "invalid" -> ~expected.valid /\ output = <<>>
         [] OTHER -> TRUE
=============================================================================
