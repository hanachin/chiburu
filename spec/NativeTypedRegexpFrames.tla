---- MODULE NativeTypedRegexpFrames ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Fault
VARIABLES input, phase, shared, events, sent, result
Vars == <<input, phase, shared, events, sent, result>>

\* 4-byte String prefixes and 8-byte integer fields. Short caps model the
\* same inclusive size check without enumerating a megabyte of bytes.
Strings == [bytes: {0, 6, 20}, dynamic: BOOLEAN, valid: BOOLEAN]
Replies == [status: 0..2, inside: BOOLEAN, shape: BOOLEAN, matches: BOOLEAN]
Inputs == [metadata: BOOLEAN, pattern: Strings, subject: Strings,
           integerOK: BOOLEAN, cap: {20, 30}, expected: BOOLEAN, reply: Replies]

StrField(name, s) == [id |-> name, size |-> 4 + s.bytes, dynamic |-> s.dynamic, valid |-> s.valid]
IntField(name, ok) == [id |-> name, size |-> 8, dynamic |-> FALSE, valid |-> ok]
Fields(i) ==
    LET metadata == <<StrField("pattern", i.pattern), IntField("flags", i.integerOK)>>
    IN IF i.metadata THEN metadata ELSE metadata \o
           <<StrField("subject", i.subject), IntField("offset", TRUE)>>

RECURSIVE PayloadSize(_)
PayloadSize(fields) == IF Len(fields) = 0 THEN 0
                       ELSE fields[1].size + PayloadSize(Tail(fields))
RECURSIVE Checked(_,_)
Checked(fields, remaining) ==
    IF Len(fields) = 0 THEN <<TRUE, <<>>>>
    ELSE LET first == fields[1]
             effect == IF first.dynamic THEN <<first.id>> ELSE <<>>
         IN IF ~first.valid \/ first.size > remaining THEN <<FALSE, effect>>
            ELSE LET rest == Checked(Tail(fields), remaining - first.size)
                 IN <<rest[1], effect \o rest[2]>>

Wire(fields) == [n \in 1..Len(fields) |-> fields[n].id]
DynamicPos(fields) == {n \in 1..Len(fields) : fields[n].dynamic}
FixedPos(fields) == (1..Len(fields)) \ DynamicPos(fields)
CanFuse(i) ==
    LET fields == Fields(i)
        fixed == SelectSeq(fields, LAMBDA f: ~f.dynamic)
    IN /\ Cardinality(DynamicPos(fields)) <= 1
       /\ \A j \in FixedPos(fields) : fields[j].valid
       /\ PayloadSize(fixed) <= i.cap
Fused(i) ==
    LET fields == Fields(i)
        effects == SelectSeq(fields, LAMBDA f: f.dynamic)
    IN << /\ (\A j \in 1..Len(effects) : effects[j].valid)
           /\ (PayloadSize(fields) <= i.cap \/ Fault = "ignore-size"),
          Wire(effects)>>

SourceReply(i) ==
    IF i.reply.status > 1 \/ ~i.reply.inside THEN <<3, "nil">>
    ELSE IF i.reply.status = 1 THEN <<1, "opaque error bytes">>
    ELSE IF (IF i.expected THEN i.reply.matches ELSE i.reply.shape) THEN <<0, "success">>
    ELSE <<3, "nil">>
SharedReply(i) ==
    CASE i.reply.status > 1 \/ (~i.reply.inside /\ Fault # "ignore-bounds") -> <<3, "nil">>
      [] i.reply.status = 1 -> <<1, IF Fault = "drop-error" THEN "nil" ELSE "opaque error bytes">>
      [] i.expected -> IF i.reply.matches \/ Fault = "skip-expected" THEN <<0, "success">> ELSE <<3, "nil">>
      [] OTHER -> IF i.reply.shape \/ Fault = "skip-decoder" THEN <<0, "success">> ELSE <<3, "nil">>

Init ==
    /\ input \in Inputs /\ phase = "prepare"
    /\ shared = FALSE /\ events = <<>> /\ sent = <<>> /\ result = <<>>

Prepare ==
    /\ phase = "prepare"
    /\ LET eligible == CanFuse(input) \/ Fault = "move-dynamic"
           checked == IF eligible THEN Fused(input) ELSE Checked(Fields(input), input.cap)
           wire == Wire(Fields(input))
       IN /\ shared' = eligible
          /\ events' = checked[2]
          /\ sent' = IF checked[1]
                     THEN IF eligible /\ Fault = "swap-fields"
                          THEN <<wire[2], wire[1]>> \o SubSeq(wire, 3, Len(wire))
                          ELSE wire
                     ELSE <<>>
          /\ result' = IF checked[1] THEN <<>> ELSE <<2, "nil">>
          /\ phase' = IF checked[1] THEN "reply" ELSE "done"
    /\ UNCHANGED input

Reply ==
    /\ phase = "reply" /\ phase' = "done"
    /\ result' = IF shared THEN SharedReply(input) ELSE SourceReply(input)
    /\ UNCHANGED <<input, shared, sent, events>>

Next == Prepare \/ Reply \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity ==
    LET source == Checked(Fields(input), input.cap)
    IN /\ (phase # "prepare" =>
              /\ events = source[2]
              /\ sent = (IF source[1] THEN Wire(Fields(input)) ELSE <<>>))
       /\ (phase = "done" =>
              result = (IF source[1] THEN SourceReply(input) ELSE <<2, "nil">>))
EventuallyDone == <>(phase = "done")
====
