/// Names for devices, like "Clever Mango". The words are those of the Flutter app,
/// see `aliasGenerator` in `app/assets/i18n/en.json`.
public nonisolated enum RandomName {
    public static func make() -> String { "\(adjectives.randomElement()!) \(fruits.randomElement()!)" }

    static let adjectives = [
        "Adorable", "Beautiful", "Big", "Bright", "Clean", "Clever", "Cool", "Cute", "Cunning", "Determined",
        "Energetic", "Efficient", "Fantastic", "Fast", "Fine", "Fresh", "Good", "Gorgeous", "Great", "Handsome",
        "Hot", "Kind", "Lovely", "Mystic", "Neat", "Nice", "Patient", "Pretty", "Powerful", "Rich", "Secret",
        "Smart", "Solid", "Special", "Strategic", "Strong", "Tidy", "Wise",
    ]
    static let fruits = [
        "Apple", "Avocado", "Banana", "Blackberry", "Blueberry", "Broccoli", "Carrot", "Cherry", "Coconut",
        "Grape", "Lemon", "Lettuce", "Mango", "Melon", "Mushroom", "Onion", "Orange", "Papaya", "Peach", "Pear",
        "Pineapple", "Potato", "Pumpkin", "Raspberry", "Strawberry", "Tomato",
    ]
}
