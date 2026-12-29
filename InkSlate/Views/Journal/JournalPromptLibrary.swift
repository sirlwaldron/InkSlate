import Foundation

enum JournalPromptLibrary {
    /// Returns today's prompt deterministically from the local calendar date (`YYYY-MM-DD`)
    /// so the Daily Prompt stays consistent across visits all day.
    static func dailyPrompt(for kind: JournalPromptKind, date: Date = Date()) -> String {
        let list = prompts(for: kind)
        guard !list.isEmpty else { return fallbackPrompt(for: kind) }
        let dayKey = JournalDailyDefaults.localDayKey(for: date)
        let seed: String
        switch kind {
        case .dailyReflection:
            seed = "daily:\(dayKey)"
        case .deepExistential:
            seed = "deep:\(dayKey)"
        }
        let index = Int(stableHash64(seed) % UInt64(list.count))
        return list[index]
    }

    /// Returns a random prompt for the given kind, excluding `current` when possible so Refresh always changes.
    static func randomPrompt(for kind: JournalPromptKind, excluding current: String? = nil) -> String {
        let list = prompts(for: kind)
        guard !list.isEmpty else { return fallbackPrompt(for: kind) }
        if let current, list.count > 1 {
            let candidates = list.filter { $0 != current }
            if let picked = candidates.randomElement() {
                return picked
            }
        }
        return list.randomElement() ?? fallbackPrompt(for: kind)
    }

    static func prompts(for kind: JournalPromptKind) -> [String] {
        switch kind {
        case .dailyReflection:
            return dailyReflection
        case .deepExistential:
            return deepExistential
        }
    }

    private static func fallbackPrompt(for kind: JournalPromptKind) -> String {
        switch kind {
        case .dailyReflection:
            return "What did you learn today?"
        case .deepExistential:
            return "What truth are you avoiding saying out loud?"
        }
    }

    private static func stableHash64(_ value: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }

    static let dailyReflection: [String] = [
        "What did you do today that felt worth doing?",
        "What did you avoid doing today and why?",
        "What moment today stuck with you and why?",
        "How did you feel when you woke up today versus now?",
        "What small thing did you do today that mattered?",
        "Who did you interact with today and what did those interactions reveal about you?",
        "What did today teach you?",
        "What did you do today that aligned with your values?",
        "Describe the quality of today in one color and explain why.",
        "What did you say today that you wish you could take back?",
        "What did today's challenges teach you about yourself?",
        "How did you treat yourself today?",
        "What did you notice about yourself today that you usually miss?",
        "What small victory happened today?",
        "How present were you today?",
        "What did you accomplish today that you're proud of?",
        "What distracted you most today?",
        "How did your body feel today?",
        "What did you consume today that nourished you?",
        "What did you consume that drained you?",
        "What did today reveal about your current season of life?",
        "What are you carrying into tomorrow that you don't need to?",
        "What did you learn about your capacity today?",
        "How did you spend your energy today?",
        "What made you laugh or smile today?",
        "What frustrated you most today?",
        "How many times today did you check out emotionally?",
        "What decision did you make today that mattered?",
        "How honest were you with yourself today?",
        "What did you give today?",
        "What did you receive today?",
        "How did you move your body today?",
        "What did you think about most today?",
        "What conversation affected you today?",
        "How did you handle something difficult today?",
        "What are you grateful for from today?",
        "What do you regret from today?",
        "What surprised you about yourself today?",
        "How did today feel in your nervous system?",
        "What old patterns showed up today?",
        "How did you honor your boundaries today?",
        "What did you learn about someone else today?",
        "How did you show up for others today?",
        "What did you create or build today?",
        "What do you want to accomplish tomorrow?",
        "What are you dreading about tomorrow?",
        "What do you want to prioritize tomorrow?",
        "How would you want to spend tomorrow if you had zero obligations?",
        "What would make tomorrow better than today?",
        "What do you want to practice tomorrow?",
        "What's one thing you want to do differently tomorrow?",
        "What do you want to create or build tomorrow?",
        "What conversation do you want to have tomorrow?",
        "What do you want tomorrow to feel like?",
        "What are you hoping for tomorrow?",
        "What small goal do you want to hit tomorrow?",
        "How do you want to move tomorrow?",
        "What do you want to eat or consume tomorrow?",
        "What boundary do you want to set tomorrow?",
        "Who do you want to connect with tomorrow?",
        "What do you want to say out loud tomorrow?",
        "How do you want to spend your free time tomorrow?",
        "What habit do you want to start tomorrow?",
        "What do you want to let go of before tomorrow starts?",
        "How will you practice self-compassion tomorrow?",
        "What challenge are you ready to face tomorrow?",
        "What are you committed to tomorrow?",
        "How do you want others to feel around you tomorrow?",
        "What do you want to notice tomorrow?",
        "What are you excited about for tomorrow?",
        "What do you want to learn tomorrow?",
        "How do you want to show up tomorrow?",
        "What do you want to be more intentional about tomorrow?",
        "How will you know tomorrow was successful?",
        "What are you willing to try tomorrow?",
        "What do you want to protect tomorrow?",
        "How do you want to feel in your body tomorrow?",
        "What risks do you want to take tomorrow?",
        "What do you want to appreciate about tomorrow?",
        "What are you choosing to focus on tomorrow?",
        "What do you want to give tomorrow?",
        "What do you want to receive tomorrow?",
        "How do you want to respond differently tomorrow?",
        "What do you want your tomorrow to be about?"
    ]

    static let deepExistential: [String] = [
        "What belief about yourself have you never questioned until now?",
        "Describe a moment when someone saw you differently than you saw yourself. How did it change you?",
        "What would you do if you knew no one would judge you?",
        "Write about a time you felt truly seen by another person.",
        "What patterns do you keep repeating even though they hurt you?",
        "If your body could speak, what would it tell you about how you've been treating it?",
        "What does home mean to you, and where is it really?",
        "Describe the gap between who you pretend to be and who you actually are.",
        "What fear have you been carrying for so long you forgot you had it?",
        "Write about someone who hurt you. Can you understand why they did it?",
        "What would you need to forgive yourself for?",
        "Describe a moment when you felt fully alive. What were you doing?",
        "What would change if you stopped seeking approval?",
        "Write a letter to your younger self. What would you tell them?",
        "What parts of yourself have you hidden away, and why?",
        "Describe your relationship with your body and how it has changed over time.",
        "What legacy do you want to leave behind?",
        "When did you stop believing you were enough?",
        "Write about a time you chose the harder path. Was it worth it?",
        "What does vulnerability actually mean to you?",
        "Describe the last time you felt lonely even though you were surrounded by people.",
        "What truth have you been avoiding saying out loud?",
        "How do your past experiences shape the way you see the world?",
        "Write about what it means to be a good person to you specifically.",
        "What would you grieve if it disappeared from your life?",
        "Describe a moment when you realized something fundamental about yourself.",
        "What parts of your childhood still live in you?",
        "If you removed one fear, how would your life be different?",
        "Write about the last time you genuinely apologized to someone.",
        "What does home feel like in your body?",
        "Describe your relationship with time and mortality.",
        "What do you need to let go of?",
        "When do you feel most like yourself?",
        "Write about a belief you were raised with that you've since rejected.",
        "What would happen if you stopped playing small?",
        "Describe the moments when you felt seen by life itself.",
        "Write about a person whose forgiveness you still need.",
        "What needs are you not allowing yourself to have?",
        "Describe what freedom would actually feel like for you.",
        "What truth about yourself are you still learning to accept?",
        "Write about a time you put someone else's needs before your own survival.",
        "What does it mean to take up space?",
        "Describe the relationship between your thoughts and your pain.",
        "What would you do if you had already failed?",
        "Write about someone you've outgrown and what that feels like.",
        "Describe a moment when you chose yourself.",
        "What generational patterns are you trying to break?",
        "Write about what unconditional love means to you now.",
        "If your life was a story, what chapter are you in?",
        "What do you want people to know about your struggle?",
        "Describe the difference between self-care and avoiding feelings.",
        "What would it take for you to trust yourself?",
        "Describe a time you felt the weight of expectations that weren't yours.",
        "Write about your relationship with control.",
        "What does healing actually look like in your life?",
        "Describe the parts of yourself you're learning to love.",
        "What would you say to someone living your exact struggle?",
        "Write about a moment when your defenses cracked open.",
        "What are you honoring about your past?",
        "Describe what safety means in your body and mind.",
        "What belief about love are you unlearning?",
        "Write about the dreams you've let go of and why.",
        "What do you need to hear from yourself?",
        "Describe your relationship with your own power.",
        "What would change if you stopped abandoning yourself?",
        "Write about a moment you realized you were stronger than you thought.",
        "What parts of your identity are you still defining?",
        "Describe the gap between your values and your actions.",
        "What are you becoming?",
        "Write about your relationship with failure.",
        "What would it mean to truly honor yourself?",
        "Describe the conversations you wish you'd had.",
        "Write about what you're choosing every single day.",
        "What would happen if you let people see your darkness?",
        "What patterns in relationships keep showing up?",
        "Write about what you need to grieve to move forward.",
        "What are you learning about yourself right now?",
        "Describe your relationship with your own voice.",
        "What would freedom actually cost you?",
        "What do you want to stop explaining?",
        "Describe the moment you realized you had a choice.",
        "What are you becoming through this pain?",
        "Write about the stories you keep telling yourself.",
        "What does it mean to belong to yourself?",
        "What have you learned about yourself by being hurt?",
        "Write about what you're protecting by staying guarded.",
        "What truth would set you free?",
        "Describe the version of yourself you're building.",
        "What would happen if you stopped waiting?",
        "Write about how you've survived what tried to break you.",
        "What do you want your life to mean?"
    ]
}
