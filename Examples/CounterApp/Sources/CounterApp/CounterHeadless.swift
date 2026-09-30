//
//  CounterHeadless.swift
//  CounterApp
//
//  The whole adapter: the app's model as a HeadlessApplication, one screen, two actions.
//

#if DEBUG
import HeadlessKit

extension Counter: HeadlessApplication {
	func currentScreen() -> any HeadlessScreen { CounterScreen(counter: self) }
}

/// What the view shows, and what its two buttons do, calling the same model methods.
struct CounterScreen: HeadlessScreen {
	let counter: Counter

	var route: Route { "counter" }

	func state() -> JSONValue { ["count": .number(Double(counter.count))] }

	func actions() -> [HeadlessAction] {
		[
			HeadlessAction("increment", summary: "Add one.") { [counter] _ in
				counter.increment()
				return nil
			},
			HeadlessAction("reset", summary: "Back to zero.") { [counter] _ in
				counter.reset()
				return nil
			}
		]
	}
}
#endif
