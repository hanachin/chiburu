---- MODULE NativeRackTextLifecycle ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES rackMode, acceptsRefs, phase, instance, stores, handles, observed, encoded,
          byteReads, materialized, copied, attempted, acceptedAgain
Vars == <<rackMode, acceptsRefs, phase, instance, stores, handles, observed, encoded,
          byteReads, materialized, copied, attempted, acceptedAgain>>

\* Both requests use one compiled module. Each bind owns its instance and string table.
Requests == 1..2
RackValue(r) == <<r, CASE rackMode[r] = "ill-formed" -> "replacement"
                       [] rackMode[r] = "binary" -> "bytes"
                       [] OTHER -> "rack">>
D1Value(r) == <<r, "D1">>
RackRef(r) == rackMode[r] = "well-formed"
Owner(r) == IF Fault = "share-instance" THEN 1 ELSE r
Table(r) == IF Fault = "share-table" THEN 1 ELSE instance[r]
ExpectedWrites(r) == (IF rackMode[r] = "ill-formed" THEN 1 ELSE 0) +
                      (IF acceptsRefs[r] THEN 0 ELSE 1)
Response(kind, payload, ids) == [kind |-> kind, payload |-> payload, ids |-> ids]

Init == /\ rackMode \in [Requests -> {"well-formed", "ill-formed", "binary"}]
        /\ acceptsRefs \in [Requests -> BOOLEAN]
        /\ phase = [r \in Requests |-> "ready"] /\ instance = [r \in Requests |-> 0]
        /\ stores = [r \in Requests |-> <<>>] /\ handles = [r \in Requests |-> <<0, 0>>]
        /\ observed = [r \in Requests |-> <<>>] /\ encoded = [r \in Requests |-> 0]
        /\ byteReads = [r \in Requests |-> 0] /\ materialized = byteReads
        /\ copied = [r \in Requests |-> Response("pending", <<>>, <<>>)]
        /\ attempted = {} /\ acceptedAgain = {}

Bind(r) ==
    /\ phase[r] = "ready" /\ phase' = [phase EXCEPT ![r] = "bound"]
    /\ instance' = [instance EXCEPT ![r] = Owner(r)]
    /\ stores' = [stores EXCEPT ![IF Fault = "share-table" THEN 1 ELSE Owner(r)] = <<>>]
    /\ UNCHANGED <<rackMode, acceptsRefs, handles, observed, encoded,
                   byteReads, materialized, copied, attempted, acceptedAgain>>

Start(r) ==
    /\ phase[r] = "bound" /\ phase' = [phase EXCEPT ![r] = "waiting"]
    /\ LET byRef == RackRef(r) /\ Fault # "encode-ingress"
           id == Len(stores[Table(r)]) + 1
       IN /\ stores' = IF byRef THEN [stores EXCEPT ![Table(r)] = Append(@, RackValue(r))] ELSE stores
          /\ handles' = [handles EXCEPT ![r][1] = IF byRef THEN id ELSE 0]
          /\ encoded' = [encoded EXCEPT ![r] = @ + (IF byRef \/ rackMode[r] = "binary" THEN 0 ELSE 1)]
    /\ UNCHANGED <<rackMode, acceptsRefs, instance, observed,
                   byteReads, materialized, copied, attempted, acceptedAgain>>

ResumeD1(r) ==
    /\ phase[r] = "waiting" /\ phase' = [phase EXCEPT ![r] = "reply"]
    /\ LET byRef == (acceptsRefs[r] \/ Fault = "unnegotiated-reply") /\ Fault # "encode-ingress"
           id == Len(stores[Table(r)]) + 1
       IN /\ stores' = IF byRef THEN [stores EXCEPT ![Table(r)] = Append(@, D1Value(r))] ELSE stores
          /\ handles' = [handles EXCEPT ![r][2] = IF byRef THEN id ELSE 0]
          /\ encoded' = [encoded EXCEPT ![r] = @ + (IF byRef THEN 0 ELSE 1)]
    /\ UNCHANGED <<rackMode, acceptsRefs, instance, observed,
                   byteReads, materialized, copied, attempted, acceptedAgain>>

\* A guest byte access caches the UTF-8 bytes in that Ruby string header.
ReadBytes(r) ==
    /\ phase[r] = "reply" /\ byteReads[r] < 2
    /\ byteReads' = [byteReads EXCEPT ![r] = @ + 1]
    /\ materialized' = IF handles[r][2] # 0 /\ (byteReads[r] = 0 \/ Fault = "rewrite-byte-view")
                       THEN [materialized EXCEPT ![r] = @ + 1] ELSE materialized
    /\ UNCHANGED <<rackMode, acceptsRefs, phase, instance, stores, handles, observed,
                   encoded, copied, attempted, acceptedAgain>>

Resolve(r, id, inline) == IF id = 0 THEN inline
                         ELSE IF id <= Len(stores[Table(r)]) THEN stores[Table(r)][id] ELSE <<0, "missing">>
Respond(r) ==
    /\ phase[r] = "reply" /\ phase' = [phase EXCEPT ![r] = "done"]
    /\ LET values == <<Resolve(r, handles[r][1], RackValue(r)), Resolve(r, handles[r][2], D1Value(r))>>
       IN /\ observed' = [observed EXCEPT ![r] = values]
          /\ copied' = [copied EXCEPT ![r] = IF Fault = "export-reference"
                               THEN Response("references", <<>>, handles[r])
                               ELSE Response("bytes", values, <<>>)]
    /\ UNCHANGED <<rackMode, acceptsRefs, instance, stores, handles, encoded,
                   byteReads, materialized, attempted, acceptedAgain>>

TryAgain(r) ==
    /\ phase[r] \in {"waiting", "reply", "done"} /\ r \notin attempted
    /\ attempted' = attempted \cup {r}
    /\ acceptedAgain' = IF Fault = "allow-reentry" THEN acceptedAgain \cup {r} ELSE acceptedAgain
    /\ UNCHANGED <<rackMode, acceptsRefs, phase, instance, stores, handles, observed, encoded,
                   byteReads, materialized, copied>>

Step(r) == Bind(r) \/ Start(r) \/ ResumeD1(r) \/ Respond(r)
AllDone == \A r \in Requests : phase[r] = "done"
Next == (\E r \in Requests : Step(r) \/ ReadBytes(r) \/ TryAgain(r)) \/ (AllDone /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ (\A r \in Requests : WF_Vars(Step(r)))
Parity ==
    /\ acceptedAgain = {}
    /\ \A r \in Requests :
        /\ phase[r] # "ready" => instance[r] = r
        /\ \A id \in 1..Len(stores[r]) : stores[r][id][1] = r
        /\ phase[r] \in {"waiting", "reply", "done"} => (handles[r][1] # 0) = RackRef(r)
        /\ phase[r] \in {"reply", "done"} => (handles[r][2] # 0) = acceptsRefs[r]
        /\ materialized[r] = IF acceptsRefs[r] /\ byteReads[r] > 0 THEN 1 ELSE 0
        /\ phase[r] = "done" =>
            /\ observed[r] = <<RackValue(r), D1Value(r)>>
            /\ copied[r] = Response("bytes", observed[r], <<>>)
            /\ encoded[r] = ExpectedWrites(r)
EventuallyDone == <>AllDone
====
