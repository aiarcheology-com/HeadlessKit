//
//  ProbesApp.swift
//  ProbesApp
//
//  An app with no model and no adapter: every fact lives in view @State. The views report what
//  they show and what they can do with HeadlessKitProbes' modifiers, written inline; a Debug build
//  serves them with `.headlessProbes()`, and a Release build compiles the modifiers to nothing.
//  See docs/proposals/VIEW-PROBES.md.
//

import SwiftUI
import HeadlessKitProbes
#if DEBUG
import HeadlessKitUI
#endif

@main
struct ProbesApp: App {
	var body: some Scene {
		WindowGroup {
			#if DEBUG
			FruitList().headlessProbes()
			#else
			FruitList()
			#endif
		}
	}
}

struct FruitList: View {
	static let all = ["Apple", "Apricot", "Banana", "Cherry", "Grape", "Mango", "Orange", "Peach"]

	@State private var query = ""
	@State private var path: [String] = []
	@State private var favourites: Set<String> = []

	private var matches: [String] {
		query.isEmpty ? Self.all : Self.all.filter { $0.localizedCaseInsensitiveContains(query) }
	}

	var body: some View {
		NavigationStack(path: $path) {
			List(matches, id: \.self) { fruit in
				NavigationLink(fruit, value: fruit)
			}
			.searchable(text: $query)
			.navigationTitle("Fruit")
			.navigationDestination(for: String.self) { fruit in
				FruitDetail(fruit: fruit, isFavourite: favourites.contains(fruit)) {
					favourites.formSymmetricDifference([fruit])
				}
			}
			.headlessState("query", $query)
			.headlessState("matches", encoding: matches)
			.headlessState("favourites", favourites.count)
			// With no match it stays on the list: both are declared.
			.headlessAction("open-first", summary: "Open the first match.", leadsTo: ["detail", "list"]) {
				if let first = matches.first { path.append(first) }
			}
			.headlessRoute("list")
		}
	}
}

struct FruitDetail: View {
	let fruit: String
	let isFavourite: Bool
	let toggle: () -> Void
	@Environment(\.dismiss) private var dismiss

	var body: some View {
		VStack(spacing: 16) {
			Text(fruit).font(.largeTitle)
			Button(isFavourite ? "Unfavourite" : "Favourite", action: toggle)
		}
		.headlessState("fruit", fruit)
		.headlessState("favourite", isFavourite)
		.headlessAction("toggle-favourite", summary: "Favourite or unfavourite it.") { toggle() }
		.headlessAction("back", summary: "Back to the list.", leadsTo: ["list"]) { dismiss() }
		.headlessRoute("detail")
	}
}
