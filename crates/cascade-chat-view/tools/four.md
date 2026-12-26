# Diagrams

```mermaid
flowchart TD
    A[Open the app] --> B{Signed in?}
    B -- yes --> C[Show the chats]
    B -- no --> D[Ask to sign in]
    D --> B
    C --> E((Done))
```

```mermaid
sequenceDiagram
    participant P as Phone
    participant M as Mac
    P->>M: Hello
    M-->>P: Pairing code
    Note over P,M: Only once
    P->>M: Code
```

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> Working : prompt
    Working --> Waiting : asks
    Waiting --> Working : answer
    Working --> [*]
```

```mermaid
pie title Time spent
    "Reading" : 40
    "Writing" : 35
    "Waiting" : 25
```

That is all.
