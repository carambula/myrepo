//
//  ListSelectorView.swift
//  WatchedIt
//
//  Created by Aaron Carámbula on 11/16/25.
//

import SwiftUI
import SwiftData

/// Adds a film to the person's own lists. Catalog lists are not offered: they are the same for everyone.
struct ListSelectorView: View {
    let movie: Movie

    @Environment(\.dismiss) private var dismiss
    @Query(filter: #Predicate<DataSource> { $0.type == "local" }, sort: \DataSource.name) private var lists: [DataSource]
    @State private var showNewList = false

    var body: some View {
        NavigationStack {
            Group {
                if lists.isEmpty {
                    EmptyStateView(title: "No Lists", description: "Create your first list to organize movies.")
                } else {
                    List(lists) { list in
                        Button {
                            LocalDatabaseManager.shared.toggleMovie(movie.id, in: list)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                                    Text(list.name)
                                        .foregroundStyle(DesignSystem.Color.textPrimary)
                                    if let edition = list.editionLabel, !list.name.contains(edition) {
                                        Text(edition)
                                            .captionMedium()
                                            .foregroundStyle(DesignSystem.Color.textSecondary)
                                    }
                                }
                                Spacer()
                                if contains(list) {
                                    Image(systemName: DesignSystem.Icon.checkmark)
                                        .foregroundAccent()
                                        .accessibilityLabel("In this list")
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .designSystemGroupedListRow()
                    }
                    .designSystemGroupedListStyle()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DesignSystem.Color.background)
            .tint(DesignSystem.Color.accent)
            .navigationTitle("Add to List")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("New List", systemImage: DesignSystem.Icon.add) { showNewList = true }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done", systemImage: DesignSystem.Icon.checkmark) { dismiss() }
                }
            }
            .sheet(isPresented: $showNewList) {
                NewUserListView(movieID: movie.id)
            }
        }
    }

    private func contains(_ list: DataSource) -> Bool {
        list.sourceContents?.contains { $0.movie?.id == movie.id } == true
    }
}
