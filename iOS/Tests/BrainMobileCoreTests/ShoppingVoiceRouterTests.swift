import Testing
@testable import BrainMobileCore

@Test("Explicit shopping commands route to one item")
func explicitShoppingVoiceRoutes() {
    for (phrase, item) in [
        ("Купи молоко", "молоко"),
        ("Добавь хлеб в список покупок", "хлеб"),
        ("Кончился хлеб", "хлеб")
    ] {
        let route = MobileVoiceIntentRouter.route(phrase)
        #expect(route.intent == .shoppingAdd(item: item))
        #expect(route.confidence >= MobileVoiceIntentRouter.minimumConfidence)
    }
}

@Test("Shopping routes reject negation, quotation, mixed actions, and long speech")
func shoppingVoiceRoutesExcludeNonCommands() {
    for phrase in [
        "Не купи молоко",
        "Он сказал: «Купи молоко»",
        "Мы обсуждали, что кончился хлеб",
        "Включи свет и добавь хлеб в список покупок",
        "Купи молоко " + String(repeating: "рассказ ", count: 40)
    ] {
        if case .shoppingAdd = MobileVoiceIntentRouter.route(phrase).intent {
            Issue.record("Unexpected shopping action for \(phrase)")
        }
    }
}

@Test("Shopping destinations can precede or follow the item")
func shoppingDestinationPlacement() {
    for (phrase, item) in [
        ("Добавь в список покупок молоко", "молоко"),
        ("Добавь хлеб в список покупок", "хлеб"),
        ("Добавь хлеб список покупок", "хлеб"),
        ("Add to the shopping list milk", "milk"),
        ("Add milk to the shopping list", "milk")
    ] {
        #expect(MobileVoiceIntentRouter.route(phrase).intent == .shoppingAdd(item: item))
    }
    for phrase in ["Добавь в список покупок", "Добавь список покупок", "Add to the shopping list"] {
        #expect(MobileVoiceIntentRouter.route(phrase).intent == .ambiguous(reason: "shopping_item_missing"))
    }
}
