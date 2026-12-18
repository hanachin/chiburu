---- MODULE NativeTextPages ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* request_gc/text.rs uses one page pointer per 256 bytes. Rows here
\* are slices of an arena, before and after growth. The flat oracle
\* records writes at exact byte addresses, including unaligned fields.
VARIABLES first, second, pages, fields, flat, step
vars == <<first,second,pages,fields,flat,step>>
Page(a) == a \div 256
Offset(a) == IF Fault="align" THEN 4*((a%256) \div 4) ELSE a%256
Key(a) == <<Page(a),Offset(a)>>
Init == /\ first \in {0,1,255,256}
        /\ second \in {0,1,255,256,512,513}
        /\ pages={} /\ fields={} /\ flat={} /\ step=0
\* Value 1 denotes a present, empty string. Value 0 denotes absence.
Put(address,value) ==
    /\ pages'=pages \cup {Page(address)}
    /\ fields'={x \in fields : x[1]#Key(address)} \cup {<<Key(address),value>>}
    /\ flat'={x \in flat : x[1]#address} \cup {<<address,value>>}
Grow == /\ pages'=IF Fault="grow" THEN {} ELSE pages
        /\ UNCHANGED <<fields,flat>>
Done == step=4
Next == \/ /\ ~Done /\ step'=step+1
           /\ CASE step=0 -> Put(first,1)
                [] step=1 -> Grow
                [] step=2 -> Put(second,2)
                [] OTHER -> Put(256,1)
           /\ UNCHANGED <<first,second>>
        \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>Done
Read(a) == IF Page(a) \in pages THEN {v \in 1..2 : <<Key(a),v>> \in fields} ELSE {}
Parity == \A a \in {0,1,254,255,256,257,512,513} :
    Read(a) = {v \in 1..2 : <<a,v>> \in flat}
\* Live reference slots, excluding GC object headers and transient old
\* roots. A dense slice pays for the additional page pointers.
Report == Done => Measure("text-pages","reference-slots",3*256,3+Cardinality(pages)*256,<<first,second>>)
====
