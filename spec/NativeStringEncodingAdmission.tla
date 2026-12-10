---- MODULE NativeStringEncodingAdmission ----
EXTENDS Naturals
CONSTANT Fault

VARIABLES needsRuntimeEncoding, needsInlineArrays, eagerRefusal, budget,
          runtimeEncoding, inlineArrays, encodingRetries, candidate, work, passes, phase
Inputs == <<needsRuntimeEncoding, needsInlineArrays, eagerRefusal, budget>>
Settings == <<runtimeEncoding, inlineArrays, encodingRetries>>
Vars == <<Inputs, Settings, candidate, work, passes, phase>>

PassSettings == [runtimeEncoding |-> runtimeEncoding, inlineArrays |-> inlineArrays]

Init ==
    /\ needsRuntimeEncoding \in BOOLEAN /\ needsInlineArrays \in BOOLEAN
    /\ eagerRefusal \in BOOLEAN /\ budget \in 1..4
    /\ runtimeEncoding = (Fault # "start-narrow") /\ inlineArrays = FALSE
    /\ encodingRetries = 0
    /\ candidate = {} /\ work = 0 /\ passes = 0 /\ phase = "analyze"

\* Abstract the work of a whole admission pass as one unit. Its graph is
\* provisional until the pass can finish without a change in representation.
Analyze ==
    /\ phase = "analyze" /\ work < budget
    /\ candidate' = {PassSettings}
    /\ work' = work + 1 /\ passes' = passes + 1 /\ phase' = "resolve"
    /\ UNCHANGED <<Inputs, Settings>>

NeedsArrayFallback == needsInlineArrays /\ ~inlineArrays
NeedsRetagRetry == needsRuntimeEncoding /\ ~runtimeEncoding
NeedsEncodingFallback ==
    /\ eagerRefusal /\ runtimeEncoding /\ ~inlineArrays
    /\ (encodingRetries = 0 \/ Fault = "repeat-encoding-fallback")

Retry ==
    /\ phase = "resolve"
    /\ NeedsEncodingFallback \/ NeedsArrayFallback \/ NeedsRetagRetry
    /\ IF NeedsEncodingFallback
       THEN /\ encodingRetries' = encodingRetries + 1 /\ inlineArrays' = FALSE
            /\ runtimeEncoding' = (Fault = "keep-encoding-after-refusal")
       ELSE /\ UNCHANGED encodingRetries
            /\ IF NeedsArrayFallback
               THEN /\ inlineArrays' = TRUE
                    /\ runtimeEncoding' = (Fault = "keep-encoding-after-array-fallback")
               ELSE /\ UNCHANGED inlineArrays /\ runtimeEncoding' = TRUE
    /\ candidate' = IF Fault = "keep-provisional-graph" THEN candidate ELSE {}
    /\ work' = IF Fault = "reset-work" THEN 0 ELSE work
    /\ phase' = "analyze"
    /\ UNCHANGED <<Inputs, passes>>

Publish ==
    /\ phase = "resolve"
    /\ ~NeedsEncodingFallback /\ ~NeedsArrayFallback
    /\ ~NeedsRetagRetry \/ Fault = "publish-before-retag"
    /\ phase' = "published"
    /\ UNCHANGED <<Inputs, Settings, candidate, work, passes>>

Exhaust ==
    /\ phase = "analyze" /\ work = budget
    /\ phase' = "exhausted"
    /\ UNCHANGED <<Inputs, Settings, candidate, work, passes>>

Next == Analyze \/ Retry \/ Publish \/ Exhaust
        \/ (phase \in {"published", "exhausted"} /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)

InitialEncoding == passes = 0 => runtimeEncoding
ArrayFallback ==
    (phase = "analyze" /\ passes = 1 + encodingRetries /\ inlineArrays) => ~runtimeEncoding
EncodingFallback ==
    /\ encodingRetries <= 1
    /\ (phase = "analyze" /\ encodingRetries = 1 /\ passes = 1) => ~runtimeEncoding
PassLocalGraph == IF phase \in {"analyze", "exhausted"}
                  THEN candidate = {} ELSE candidate = {PassSettings}
Publication == phase = "published" => ~NeedsEncodingFallback /\ ~NeedsArrayFallback /\ ~NeedsRetagRetry
Accounting == work = passes /\ work <= budget
EventuallyDone == <>(phase \in {"published", "exhausted"})
====
