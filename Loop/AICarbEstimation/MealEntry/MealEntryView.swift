//
//  MealEntryView.swift
//  Loop
//
//  Meal-entry screen, rebuilt on native iOS 26 controls.
//
//  Layout: two floating Liquid Glass bubbles pinned to the top — the meal time
//  on the left, the meal identity on the right — over a scroll of carb boxes.
//
//  No value editor can trap you:
//    • both times     → a chip opening `TimePickerPanel`: hour/minute wheels over
//                       three round buttons (day, step, hold to reset)
//    • absorption     → a chip + wheel in a self-dismissing popover
//    • bubble, panel  → close on a tap anywhere around them
//  The time panel floats above the screen and never moves the chip that opened
//  it. An earlier version inlined `.wheel` pickers, which pushed that chip out
//  from under the user's finger and left no reliable way back out.
//
//  AI compatibility: this file is presentation only. `MealEntryViewModel` is
//  untouched, so AI prefill of the name, emoji and sub-blocks still applies.
//

import SwiftUI
import UIKit
import LoopKit
import LoopKitUI

struct MealEntryView: View {
    @ObservedObject var viewModel: MealEntryViewModel
    @Environment(\.dismissAction) private var dismiss
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference

    @State private var isMealBubbleOpen = false

    /// The time whose panel is open, if any, and the chip the panel hangs from.
    private enum TimeTarget: Hashable { case meal, block(UUID) }
    @State private var openTime: TimeTarget?
    @State private var openTimeChip: CGRect = .zero
    /// Where each time chip is. A plain reference on purpose: the chips move on
    /// every scroll step, and that must not redraw the screen.
    private final class ChipFrames { var frames: [TimeTarget: CGRect] = [:] }
    @State private var chipFrames = ChipFrames()
    private static let coordinateSpaceName = "mealEntry"

    /// Shared namespace so the bubbles morph as one glass material.
    @Namespace private var bubbleGlass

    @State private var showFavorites = false
    @State private var showPhotoPicker = false
    @State private var showPhotoOrEmojiChoice = false
    @State private var showMealEmojiPicker = false
    @State private var headerPickerSource: UIImagePickerController.SourceType = .photoLibrary
    @State private var emojiPickerBlockID: UUID?
    /// Which block's absorption wheel is showing, if any.
    @State private var absorptionPickerBlockID: UUID?
    @State private var showDeleteConfirm = false

    @FocusState private var amountFocus: UUID?

    /// Drives the floating pill's clearance above the numeric keypad.
    @StateObject private var keyboard = LoopKeyboardObserver()

    /// Height reserved at the top of the scroll so the collapsed bubbles never
    /// sit over a carb box.
    private static let topBubbleReservedHeight: CGFloat = 58
    private static let bubbleWidth: CGFloat = 236

    var body: some View {
        NavigationView {
            ZStack(alignment: .bottomTrailing) {
                Color.loopScreenBackground
                    .ignoresSafeArea()
                    .onTapGesture { collapseMealBubble() }

                ScrollView {
                    VStack(spacing: 16) {
                        Color.clear.frame(height: Self.topBubbleReservedHeight)
                        ForEach($viewModel.subBlocks) { $block in
                            subBlockCard($block)
                        }
                        if viewModel.canAddSubBlock {
                            addSubBlockButton
                        }
                        Color.clear.frame(height: 112) // room for the floating pill
                    }
                    .padding(.horizontal, 16)
                    .animation(.spring(response: 0.35, dampingFraction: 0.82), value: viewModel.subBlocks.count)
                }
                .scrollDismissesKeyboard(.interactively)

                // Dismiss layer for the bubbles. Above the scroll content but
                // below the bubbles themselves, so tapping ANYWHERE around an
                // open bubble closes it. `Color.clear` is unreliable for hit
                // testing — a hair of opacity is not.
                if isMenuInteractionShieldPresented {
                    Color.black.opacity(0.001)
                        .ignoresSafeArea()
                        .onTapGesture { dismissMenus() }
                }

                continuePill
                bolusNavigationLink
            }
            .overlay(alignment: .top) { topBubbles }
            .overlay { timePanelLayer }
            .coordinateSpace(.named(Self.coordinateSpaceName))
            .navigationTitle(viewModel.isFavoriteEditing
                ? Text("Favorite Meal", comment: "Favorite meal editor title")
                : Text("Add Meal", comment: "Meal entry screen title"))
            .navigationBarTitleDisplayMode(.inline)
            .loopSoftTopEdge()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        viewModel.discardChanges()
                        dismiss()
                    } label: { Text("Cancel", comment: "Button label for cancel") }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: confirmSubmit) {
                        viewModel.isFavoriteEditing
                            ? Text("Save", comment: "Button label to save a favorite meal")
                            : Text("Continue", comment: "Button label for continue")
                    }
                    .disabled(viewModel.submitDisabled)
                }
            }
            .sheet(isPresented: $showPhotoPicker) {
                MealImagePicker(image: $viewModel.mealImage, source: headerPickerSource) { viewModel.usesPhoto = $0 }
            }
            .confirmationDialog(
                Text("Meal Photo", comment: "Meal photo chooser title"),
                isPresented: $showPhotoOrEmojiChoice, titleVisibility: .visible
            ) {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button(NSLocalizedString("Take Photo", comment: "Take photo")) {
                        headerPickerSource = .camera; showPhotoPicker = true
                    }
                }
                Button(NSLocalizedString("Choose from Library", comment: "Choose from library")) {
                    headerPickerSource = .photoLibrary; showPhotoPicker = true
                }
                Button(NSLocalizedString("Choose Emoji", comment: "Pick a meal emoji")) {
                    viewModel.usesPhoto = false
                    showMealEmojiPicker = true
                }
            }
            .sheet(isPresented: $showMealEmojiPicker) {
                EmojiPickerSheet { picked in
                    let trimmed = picked.trimmingCharacters(in: .whitespaces)
                    if let first = trimmed.first { viewModel.mealEmoji = String(first) }
                    viewModel.usesPhoto = false
                    showMealEmojiPicker = false
                }
            }
            .sheet(isPresented: Binding(get: { emojiPickerBlockID != nil },
                                        set: { if !$0 { emojiPickerBlockID = nil } })) {
                EmojiPickerSheet { picked in
                    if let id = emojiPickerBlockID { viewModel.setCustomEmoji(picked, for: id) }
                    emojiPickerBlockID = nil
                }
            }
            .onChange(of: viewModel.shouldDismiss) { _, finished in
                if finished { dismiss() }
            }
            .sensoryFeedback(.impact(weight: .light), trigger: viewModel.subBlocks.count)
            .sensoryFeedback(.selection, trigger: isMealBubbleOpen)
            .sensoryFeedback(.selection, trigger: openTime)
            .sensoryFeedback(.impact(flexibility: .soft), trigger: viewModel.isFavorited)
            .sensoryFeedback(.success, trigger: viewModel.shouldDismiss) { _, new in new }
            .sensoryFeedback(.impact(weight: .medium), trigger: viewModel.timeStepCount)
            .alert(Text("Delete carb entries?", comment: "Delete confirmation title"),
                   isPresented: $showDeleteConfirm) {
                Button(NSLocalizedString("Delete", comment: "Delete"), role: .destructive) { viewModel.submit() }
                Button(NSLocalizedString("Cancel", comment: "Cancel"), role: .cancel) {}
            } message: {
                Text(String(format: NSLocalizedString("This will remove %d carb record(s) you took out of this meal.", comment: "Delete confirmation body"), viewModel.pendingDeletionCount))
            }
        }
        // Swiping the screen away would skip `discardChanges()`.
        .interactiveDismissDisabled(viewModel.hasUnconfirmedChanges)
    }

    private func confirmSubmit() {
        // A keyboard left open comes back with this screen after the bolus screen,
        // but SwiftUI then does not lift the Continue pill, which hides behind it.
        closeKeyboard()
        if viewModel.pendingDeletionCount > 0 {
            showDeleteConfirm = true
        } else {
            viewModel.submit()
        }
    }

    /// Whichever field has it: an amount or the meal name.
    private func closeKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    // MARK: - Floating top bubbles

    private func bubbleShape(expanded: Bool) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: expanded ? loopTileCornerRadius : 22, style: .continuous)
    }

    /// Both bubbles in ONE container, so the system renders them as a single
    /// glass material and they morph rather than cross-fade.
    private var topBubbles: some View {
        GlassEffectContainer(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                timeBubble
                Spacer(minLength: 0)
                mealBubble
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
    }

    private var isMenuInteractionShieldPresented: Bool {
        isMealBubbleOpen || absorptionPickerBlockID != nil
    }

    private func dismissMenus() {
        collapseMealBubble()
        absorptionPickerBlockID = nil
    }

    private func collapseMealBubble() {
        guard isMealBubbleOpen else { return }
        toggleMealBubble()
    }

    private func toggleMealBubble() {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) { isMealBubbleOpen.toggle() }
    }

    // MARK: Time bubble

    /// The meal time IS the start time — the universal offset control is gone,
    /// so setting this propagates to every carb box.
    private var mealTimeBinding: Binding<Date> {
        Binding(
            get: { viewModel.mealTime },
            set: { viewModel.setMealTime($0) }
        )
    }

    private var timeBubble: some View {
        Button { openTimePanel(.meal) } label: {
            Text(MealDay.timeText(viewModel.mealTime))
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
        }
        .buttonStyle(timeChipStyle(.meal))
        .glassEffectID("mealTimeBubble", in: bubbleGlass)
        .modifier(tracksChip(.meal))
    }

    // MARK: Time panel

    private func timeChipStyle(_ target: TimeTarget) -> GlassButtonStyle<Capsule> {
        GlassButtonStyle(openTime == target
            ? .regular.tint(Color.loopSelectionTint).interactive()
            : .regular.interactive(), in: Capsule())
    }

    /// Keeps the chip's frame, and moves an open panel along with its chip.
    private func tracksChip(_ target: TimeTarget) -> some ViewModifier {
        ChipFrameReader(coordinateSpace: Self.coordinateSpaceName) { frame in
            chipFrames.frames[target] = frame
            if openTime == target { openTimeChip = frame }
        }
    }

    private func openTimePanel(_ target: TimeTarget) {
        closeKeyboard()
        collapseMealBubble()
        openTimeChip = chipFrames.frames[target] ?? .zero
        withAnimation(TimePickerPanel.openAnimation) { openTime = target }
    }

    private func closeTimePanel() {
        withAnimation(TimePickerPanel.closeAnimation) { openTime = nil }
    }

    /// Looked up by id on every access, so a panel still animating out can never
    /// reach a box that is gone.
    private func offsetTimeBinding(_ id: UUID) -> Binding<Date> {
        Binding(
            get: { viewModel.subBlocks.first { $0.id == id }?.offsetTime ?? viewModel.mealTime },
            set: { date in
                guard let index = viewModel.subBlocks.firstIndex(where: { $0.id == id }) else { return }
                viewModel.subBlocks[index].offsetTime = date
            }
        )
    }

    /// The open time panel, hanging under its chip (or above it when there is no
    /// room below), over a layer that closes it on a tap anywhere around it.
    private var timePanelLayer: some View {
        GeometryReader { screen in
            let size = TimePickerPanel.size
            let margin: CGFloat = 16
            let gap: CGFloat = 10
            let isBelow = openTimeChip.maxY + gap + size.height <= screen.size.height
            let x = min(max(openTimeChip.midX - size.width / 2, margin),
                        screen.size.width - margin - size.width)
            let y = isBelow ? openTimeChip.maxY + gap : max(0, openTimeChip.minY - gap - size.height)

            if openTime != nil {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture { closeTimePanel() }
                    // Gone at once, so the next tap is not caught while the panel leaves.
                    .transition(.identity)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel(Text("Close", comment: "Closes the open time picker"))
            }
            if let openTime {
                timePanel(openTime)
                    .frame(width: size.width, height: size.height)
                    .transition(.scale(scale: 0.2, anchor: UnitPoint(
                        x: (openTimeChip.midX - x) / size.width, y: isBelow ? 0 : 1)).combined(with: .opacity))
                    .offset(x: x, y: y)
            }
        }
    }

    @ViewBuilder
    private func timePanel(_ target: TimeTarget) -> some View {
        switch target {
        case .meal:
            TimePickerPanel(
                date: mealTimeBinding,
                stepTitle: Text("+15", comment: "Preset button: meal time 15 minutes later"),
                stepLabel: Text("15 minutes later", comment: "Accessibility label of the +15 button"),
                resetLabel: viewModel.isEditing
                    ? Text("Back to original time", comment: "Accessibility label of the hold button, editing a meal")
                    : Text("Back to now", comment: "Accessibility label of the hold button, new meal"),
                onStep: { viewModel.addToMealTime(.minutes(15)) },
                onReset: { viewModel.resetMealTime() })
        case .block(let id):
            TimePickerPanel(
                date: offsetTimeBinding(id),
                stepTitle: Text("+1h", comment: "Preset button: offset time 1 hour later"),
                stepLabel: Text("1 hour later", comment: "Accessibility label of the +1h button"),
                resetLabel: viewModel.subBlocks.first { $0.id == id }?.originalTime != nil
                    ? Text("Back to original time", comment: "Accessibility label of the hold button, editing a meal")
                    : Text("Back to meal time", comment: "Accessibility label of the hold button, new carb box"),
                onStep: { viewModel.addToOffsetTime(.hours(1), for: id) },
                onReset: { viewModel.resetOffsetTime(for: id) })
        }
    }

    // MARK: Meal bubble

    /// True only once the user actually picked something — the default plate is
    /// not worth showing next to the name.
    private var hasChosenMealGlyph: Bool {
        (viewModel.usesPhoto && viewModel.mealImage != nil)
            || viewModel.mealEmoji != MealEntryViewModel.defaultMealEmoji
    }

    @ViewBuilder
    private var mealGlyph: some View {
        if viewModel.usesPhoto, let img = viewModel.mealImage {
            Image(uiImage: img).resizable().scaledToFill()
                .frame(width: 26, height: 26).clipShape(Circle())
        } else {
            Text(viewModel.mealEmoji).font(.body)
        }
    }

    private var mealBubble: some View {
        let isOpen = isMealBubbleOpen
        return VStack(alignment: .leading, spacing: 12) {
            Button { toggleMealBubble() } label: {
                HStack(spacing: 8) {
                    if hasChosenMealGlyph { mealGlyph }
                    Text(viewModel.mealName.isEmpty
                         ? NSLocalizedString("Carbs", comment: "Default meal name when none was entered")
                         : viewModel.mealName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(viewModel.mealName.isEmpty ? .secondary : .primary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressExpandButtonStyle())

            if isOpen {
                VStack(alignment: .leading, spacing: 12) {
                    TextField(NSLocalizedString("Meal name", comment: "Placeholder for meal name"),
                              text: $viewModel.mealName)
                        .textFieldStyle(.plain)
                        .font(.subheadline)
                        .submitLabel(.done)
                        .padding(.horizontal, 16).padding(.vertical, 11)
                        .glassEffect(.regular.tint(Color.loopControlTint), in: Capsule())

                    HStack(spacing: 0) {
                        mealIconButton("camera", label: Text("Meal picture", comment: "Accessibility label of the meal photo or emoji button")) {
                            showPhotoOrEmojiChoice = true
                        }
                        if !viewModel.isFavoriteEditing {
                            Spacer()
                            // Colour only once saved, so it reads as a state.
                            mealIconButton(viewModel.isFavorited ? "heart.fill" : "heart",
                                           tint: viewModel.isFavorited ? .pink : .primary,
                                           label: viewModel.isFavorited
                                               ? Text("Remove from favorites", comment: "Accessibility label of the filled heart button")
                                               : Text("Save as favorite", comment: "Accessibility label of the heart button")) {
                                viewModel.toggleFavorite()
                            }
                            Spacer()
                            mealIconButton("list.star", label: Text("Favorite Foods", comment: "Favorites list title")) {
                                showFavorites = true
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 14)
                .transition(.opacity)
            }
        }
        .frame(width: isOpen ? Self.bubbleWidth : nil, alignment: .leading)
        .contentShape(bubbleShape(expanded: isOpen))
        .onTapGesture {}
        .glassEffect(.regular.interactive(), in: bubbleShape(expanded: isOpen))
        .glassEffectID("mealNameBubble", in: bubbleGlass)
        .sheet(isPresented: $showFavorites) { favoritesSheet }
    }

    /// The same round outline buttons as under the time panel.
    private func mealIconButton(_ symbol: String, tint: Color = .primary, label: Text,
                                action: @escaping () -> Void) -> some View {
        Button(action: action) {
            RoundGlassButton.face {
                Image(systemName: symbol)
                    .font(.body.weight(.medium))
                    .foregroundStyle(tint)
                    .contentTransition(.symbolEffect(.replace))
            }
        }
        .buttonStyle(GlassButtonStyle(in: Circle()))
        .accessibilityLabel(label)
    }

    private var favoritesSheet: some View {
        NavigationView {
            List(viewModel.favoriteMeals) { meal in
                Button {
                    viewModel.applyFavorite(meal); showFavorites = false
                } label: {
                    let emojis = meal.components.map { $0.foodEmoji }.joined()
                    Text(emojis.isEmpty ? meal.name : "\(meal.name)  \(emojis)")
                }
            }
            .navigationTitle(Text("Favorite Foods", comment: "Favorites list title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(NSLocalizedString("Cancel", comment: "Cancel")) { showFavorites = false }
                }
            }
        }
    }

    // MARK: - Card container

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(18)
            .loopTileGlass()
            .transition(.scale(scale: 0.94).combined(with: .opacity))
    }

    // MARK: - Carb sub-block

    private func settingRow<Trailing: View>(_ title: LocalizedStringKey,
                                            @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            trailing()
        }
    }

    private func pickerHitShield<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ZStack {
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0))
            content()
                .frame(width: 220, height: 180)
        }
        .frame(width: 260, height: 220)
    }

    private func subBlockCard(_ block: Binding<MealCarbSubBlock>) -> some View {
        let id = block.wrappedValue.id
        return card {
            // `spacing` is a MERGE distance, not a gap: anything above the gap
            // between the food-type circles fuses them into one blob.
            GlassEffectContainer(spacing: 0) {
                VStack(spacing: 18) {
                    // Only earns its space when there is more than one box to
                    // tell apart — the meal bubble above already names the meal.
                    if viewModel.subBlocks.count > 1 {
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(block.wrappedValue.caption.isEmpty
                                     ? NSLocalizedString("Carbs", comment: "Default carb box title")
                                     : block.wrappedValue.caption)
                                    .font(.headline)
                                Text(MealFoodEmoji.label(for: block.wrappedValue.foodEmoji))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { viewModel.removeSubBlock(id) } label: {
                                Image(systemName: "minus")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 32, height: 32)
                            }
                            .buttonStyle(GlassButtonStyle(in: Circle()))
                        }
                    }

                    // Amount — bare numerals, no box.
                    VStack(spacing: 6) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Spacer(minLength: 0)
                            TextField("0", text: block.amountText)
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                                .font(.system(size: 40, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .fixedSize()
                                .focused($amountFocus, equals: id)
                            Text("g", comment: "Grams unit")
                                .font(.title3.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { amountFocus = id }

                        if block.wrappedValue.amountText.isEmpty,
                           let lo = block.wrappedValue.suggestedGramsLow,
                           let hi = block.wrappedValue.suggestedGramsHigh {
                            Text(String(format: NSLocalizedString("Suggested %d–%d g", comment: "AI suggested carb range"), Int(lo), Int(hi)))
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    // Offset time: a chip opening the same panel as the meal time.
                    settingRow("Offset Time") {
                        Button { openTimePanel(.block(id)) } label: {
                            Text(MealDay.timeText(block.wrappedValue.offsetTime))
                                .font(.subheadline.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(timeChipStyle(.block(id)))
                        .modifier(tracksChip(.block(id)))
                    }

                    // Food type
                    settingRow("Food Type") {
                        HStack(spacing: 4) {
                            ForEach(MealFoodEmoji.presets, id: \.self) { emoji in
                                let current = block.wrappedValue.foodEmoji
                                let isCustomSlot = emoji == MealFoodEmoji.other
                                let hasCustomEmoji = !current.isEmpty && !MealFoodEmoji.presets.contains(current)
                                let display = (isCustomSlot && hasCustomEmoji) ? current : emoji
                                let isSelected = isCustomSlot
                                    ? (hasCustomEmoji || current == MealFoodEmoji.other)
                                    : current == emoji
                                Button {
                                    if isCustomSlot {
                                        emojiPickerBlockID = id
                                    } else {
                                        viewModel.selectEmoji(emoji, for: id)
                                    }
                                } label: {
                                    Text(display)
                                        .font(.title3)
                                        .frame(width: 38, height: 38)
                                        .scaleEffect(isSelected ? 1.1 : 1)
                                        .animation(.spring(response: 0.28, dampingFraction: 0.6), value: isSelected)
                                }
                                .buttonStyle(GlassButtonStyle(
                                    isSelected ? .regular.tint(Color.loopSelectionTint).interactive() : .regular.interactive(),
                                    in: Circle()))
                            }
                        }
                    }

                    // Absorption — same interaction as the times: a chip that
                    // opens a wheel in a system popover, which dismisses itself
                    // on an outside tap.
                    settingRow("Absorption Time") {
                        Button { absorptionPickerBlockID = id } label: {
                            Text(absorptionText(block.wrappedValue.absorptionTime))
                                .font(.subheadline.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(GlassButtonStyle(in: Capsule()))
                        .popover(isPresented: Binding(
                            get: { absorptionPickerBlockID == id },
                            set: { if !$0 { absorptionPickerBlockID = nil } }
                        )) {
                            pickerHitShield {
                                Picker("", selection: block.absorptionTime) {
                                    ForEach(absorptionOptions, id: \.self) { t in
                                        Text(absorptionText(t)).tag(t)
                                    }
                                }
                                .pickerStyle(.wheel)
                                .labelsHidden()
                            }
                            // Without this a popover becomes a sheet on iPhone.
                            .presentationCompactAdaptation(.popover)
                        }
                    }
                }
            }
        }
    }

    private var addSubBlockButton: some View {
        Button { viewModel.addSubBlock() } label: {
            Image(systemName: "plus")
                .font(.title2.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 56, height: 56)
        }
        .buttonStyle(GlassButtonStyle(in: Circle()))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }

    // MARK: - Continue pill

    private var continuePill: some View {
        Button(action: confirmSubmit) {
            (viewModel.isFavoriteEditing
                ? Text("Save", comment: "Floating save pill label (favorite editing)")
                : Text("Continue", comment: "Floating submit pill label"))
                // Matches the top-bar Continue EXACTLY — same body/semibold, and
                // the same LABEL colour rather than the accent. Both controls
                // perform the identical action and share an enabled state; when
                // one was blue and the other black they read as two different
                // buttons. iOS renders a `.confirmationAction` toolbar item in
                // the label colour, so that is what this follows.
                .font(.body.weight(.semibold))
                .foregroundStyle(viewModel.submitDisabled ? Color.secondary : Color.primary)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
        }
        .buttonStyle(.glass)
        .disabled(viewModel.submitDisabled)
        .padding(.horizontal, 20)
        // SwiftUI's keyboard avoidance already lifts the pill to the keypad's
        // top edge; sitting flush against it reads as the pill being part of the
        // keyboard. This is the deliberate gap above it.
        .padding(.bottom, keyboard.height > 0 ? Self.keyboardClearance : 10)
        .padding(.top, 20)
        .animation(.easeOut(duration: 0.2), value: keyboard.height > 0)
    }

    /// Gap between the floating pill and the top of the keyboard.
    private static let keyboardClearance: CGFloat = 14

    @ViewBuilder
    private var bolusNavigationLink: some View {
        if viewModel.isFavoriteEditing {
            EmptyView()
        } else {
            let isActive = Binding(get: { viewModel.bolusViewModel != nil },
                                   set: { if !$0 { viewModel.bolusViewModel = nil } })
            NavigationLink(isActive: isActive) {
                if let vm = viewModel.bolusViewModel {
                    BolusEntryView(viewModel: vm)
                        .environmentObject(displayGlucosePreference)
                        .environment(\.dismissAction, dismiss)
                }
            } label: { EmptyView() }
            .frame(width: 0, height: 0).opacity(0)
        }
    }

    // MARK: - Helpers

    private var absorptionOptions: [TimeInterval] {
        stride(from: LoopConstants.minCarbAbsorptionTime,
               through: LoopConstants.maxCarbAbsorptionTime,
               by: 1800).map { $0 }
    }

    private func absorptionText(_ t: TimeInterval) -> String {
        String(format: "%.1f h", t / 3600)
    }
}

// MARK: - Time panel

/// Day arithmetic for the meal and offset times, counted in days from today.
enum MealDay {
    static func offset(of date: Date) -> Int {
        let calendar = Calendar.current
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: Date()),
                                       to: calendar.startOfDay(for: date)).day ?? 0
    }

    /// The same clock time on another day.
    static func move(_ date: Date, toDay day: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: day - offset(of: date), to: date) ?? date
    }

    /// "Yesterday", "Today", "Tomorrow", or the date itself for any other day.
    static func name(of date: Date) -> String { nameFormatter.string(from: date) }

    /// The clock time, led by the day when it is not today, so a time on another
    /// day can never pass for one today.
    static func timeText(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        return offset(of: date) == 0 ? time : "\(name(of: date)) \(time)"
    }

    private static let nameFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()
}

private struct ChipFrameReader: ViewModifier {
    let coordinateSpace: String
    let onChange: (CGRect) -> Void

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGRect.self) { $0.frame(in: .named(coordinateSpace)) } action: { onChange($0) }
    }
}

/// Hour and minute wheels on a glass panel, over three round glass buttons:
/// the day, a step forward, and hold-to-reset. Both times on the meal screen use it.
private struct TimePickerPanel: View {
    @Binding var date: Date
    let stepTitle: Text
    let stepLabel: Text
    let resetLabel: Text
    let onStep: () -> Void
    let onReset: () -> Void

    static let openAnimation: Animation = .spring(response: 0.40, dampingFraction: 0.78)
    static let closeAnimation: Animation = .spring(response: 0.30, dampingFraction: 0.92)

    private static let wheelSize = CGSize(width: 232, height: 196)
    private static let wheelInset: CGFloat = 6
    private static let buttonGap: CGFloat = 9
    private static let cornerRadius: CGFloat = 34
    static let size = CGSize(width: wheelSize.width + 2 * wheelInset,
                             height: wheelSize.height + 2 * wheelInset + buttonGap + RoundGlassButton.diameter)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSettled = false

    var body: some View {
        // `spacing` is the distance at which glass merges. Small, so the buttons pull
        // away from the panel like drops, and the hold ring stays apart from both.
        GlassEffectContainer(spacing: 2) {
            VStack(spacing: Self.buttonGap) {
                TimeWheels(date: $date)
                    .frame(width: Self.wheelSize.width, height: Self.wheelSize.height)
                    .padding(Self.wheelInset)
                    .contentShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
                    .onTapGesture {}
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))

                HStack(spacing: 20) {
                    emerging(0) { dayButton }
                    emerging(1) { stepButton }
                    emerging(2) { HoldToResetButton(label: resetLabel, action: onReset) }
                }
            }
        }
        .onAppear { isSettled = true }
    }

    /// Each button drops out from under the panel, a beat after the one before.
    private func emerging<Content: View>(_ index: Double, @ViewBuilder content: () -> Content) -> some View {
        let isOut = isSettled || reduceMotion
        return content()
            .scaleEffect(isOut ? 1 : 0.5)
            .offset(y: isOut ? 0 : -(RoundGlassButton.diameter + Self.buttonGap) * 0.8)
            .animation(.spring(response: 0.46, dampingFraction: 0.70).delay(0.06 + 0.05 * index), value: isSettled)
    }

    private var dayButton: some View {
        Menu {
            // Keeps the clock time and changes only the day.
            Picker("", selection: Binding(
                get: { MealDay.offset(of: date) },
                set: { date = MealDay.move(date, toDay: $0) }
            )) {
                ForEach([-1, 0, 1], id: \.self) { day in
                    Text(MealDay.name(of: MealDay.move(Date(), toDay: day))).tag(day)
                }
            }
            .pickerStyle(.inline)
        } label: {
            RoundGlassButton.face {
                Image(systemName: "calendar")
                    .font(.body.weight(.medium))
                    .foregroundStyle(MealDay.offset(of: date) == 0 ? Color.primary : Color.accentColor)
            }
        }
        .buttonStyle(GlassButtonStyle(in: Circle()))
        .accessibilityLabel(Text("Day", comment: "Accessibility label of the day button"))
        .accessibilityValue(Text(MealDay.name(of: date)))
    }

    private var stepButton: some View {
        Button(action: onStep) {
            RoundGlassButton.face {
                stepTitle
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .foregroundStyle(Color.primary)
            }
        }
        .buttonStyle(GlassButtonStyle(in: Circle()))
        .accessibilityLabel(stepLabel)
    }
}

/// The shared size of the meal screen's round buttons.
private enum RoundGlassButton {
    static let diameter: CGFloat = 48

    static func face<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(width: diameter, height: diameter)
            .contentShape(Circle())
    }
}

/// The system's hour and minute wheels. UIKit's own picker, because it draws its
/// rounded selection bar at whatever width it is given, where SwiftUI's wheel
/// style keeps its full width and gets the bar's ends cut off.
private struct TimeWheels: UIViewRepresentable {
    @Binding var date: Date

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIDatePicker {
        let picker = UIDatePicker()
        picker.datePickerMode = .time
        picker.preferredDatePickerStyle = .wheels
        picker.date = date
        picker.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        return picker
    }

    func updateUIView(_ picker: UIDatePicker, context: Context) {
        context.coordinator.parent = self
        // Only when the minute differs, so a redraw never stops a spinning wheel.
        if !Calendar.current.isDate(picker.date, equalTo: date, toGranularity: .minute) {
            picker.setDate(date, animated: true)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIDatePicker, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: uiView.intrinsicContentSize)
    }

    final class Coordinator: NSObject {
        var parent: TimeWheels
        init(_ parent: TimeWheels) { self.parent = parent }

        @objc func changed(_ picker: UIDatePicker) { parent.date = picker.date }
    }
}

/// A round glass button that acts only after being held, like a console game's
/// hold prompt: while held, a ring of the same glass closes clockwise around it,
/// a small gap away. At rest there is no ring. Let go early and it runs back, so a
/// stray tap cannot throw away a chosen time.
private struct HoldToResetButton: View {
    let label: Text
    let action: () -> Void

    private static let holdDuration = 0.8
    private static let ringWidth: CGFloat = 3.5
    private static let ringGap: CGFloat = 3

    @State private var isPressed = false
    @State private var fill: CGFloat = 0
    /// Drops to 0 at the end, so the closed ring thins away.
    @State private var fillWidth = ringWidth
    @State private var turns = 0.0
    @State private var completed = 0

    var body: some View {
        RoundGlassButton.face {
            Image(systemName: "arrow.counterclockwise")
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.primary)
                .rotationEffect(.degrees(-360 * turns))
        }
        // Not `.interactive()`: that swells under the finger and covers the ring.
        .glassEffect(glass, in: Circle())
        .background {
            Color.clear
                .glassEffect(glass, in: HoldRing(progress: fill, width: fillWidth))
                .padding(-(Self.ringGap + Self.ringWidth / 2))
                .allowsHitTesting(false)
        }
        .onLongPressGesture(minimumDuration: Self.holdDuration, maximumDistance: 40, perform: finish,
                            onPressingChanged: pressingChanged)
        .sensoryFeedback(.impact(weight: .light), trigger: isPressed) { _, new in new }
        .sensoryFeedback(.success, trigger: completed)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { action() }
    }

    /// One glass for the button and its ring, in the app's selected tint while
    /// held: untinted, a thin ring is lost against the background.
    private var glass: Glass {
        isPressed ? .regular.tint(Color.loopSelectionTint) : .regular
    }

    private func pressingChanged(_ pressing: Bool) {
        isPressed = pressing
        if pressing {
            fillWidth = Self.ringWidth
            withAnimation(.linear(duration: Self.holdDuration)) { fill = 1 }
        } else if fillWidth > 0 {
            withAnimation(.smooth(duration: 0.3)) { fill = 0 }
        }
    }

    /// The closed ring thins away while the arrow makes one turn back.
    private func finish() {
        completed += 1
        fill = 1
        withAnimation(.smooth(duration: 0.35)) {
            fillWidth = 0
        } completion: {
            if !isPressed { fill = 0 }
        }
        withAnimation(.spring(response: 0.6, dampingFraction: 0.75)) { turns += 1 }
        action()
    }
}

/// The closed part of a ring, clockwise from the top, centred on its frame's edge.
private struct HoldRing: Shape {
    var progress: CGFloat
    var width: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(progress, width) }
        set { progress = newValue.first; width = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        // Below these it is only two round caps or a hairline of glass edge, which
        // would linger as the ring runs back or thins away.
        guard progress > 0.02, width > 1 else { return Path() }
        return Path { path in
            path.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: rect.width / 2,
                        startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * progress), clockwise: false)
        }
        .strokedPath(StrokeStyle(lineWidth: width, lineCap: .round))
    }
}

// MARK: - Emoji and photo pickers
// (moved here from the removed AI photo screen; the meal screen still uses them)

/// One searchable food-emoji entry: the emoji plus keywords to match against.
struct FoodEmoji: Hashable {
    let emoji: String
    let keywords: [String]
}

/// A curated, SEARCHABLE food-emoji grid (modeled on Loop's own food-type picker
/// rather than the system emoji keyboard). Calls `onPick` and dismisses.
struct EmojiPickerSheet: View {
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private let columns = Array(repeating: GridItem(.flexible(minimum: 40)), count: 6)

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if query.isEmpty {
                        ForEach(EmojiLibrary.sections, id: \.title) { sec in
                            section(title: sec.title, items: sec.items)
                        }
                    } else {
                        let results = EmojiLibrary.search(query)
                        if results.isEmpty {
                            Text("No matching food emoji", comment: "Empty emoji search result")
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 40)
                        } else {
                            grid(items: results)
                        }
                    }
                }
                .padding()
            }
            .navigationTitle(Text("Choose Emoji", comment: "Emoji picker title"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: Text("Search food", comment: "Emoji search field prompt"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(NSLocalizedString("Cancel", comment: "Cancel")) { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func section(title: String, items: [FoodEmoji]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.footnote).foregroundStyle(.secondary)
            grid(items: items)
        }
    }

    private func grid(items: [FoodEmoji]) -> some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(items, id: \.self) { item in
                Button {
                    onPick(item.emoji); dismiss()
                } label: {
                    Text(item.emoji).font(.system(size: 30))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(PressExpandButtonStyle())
            }
        }
    }
}

/// Curated, keyword-tagged food-emoji library for the picker. Grouped by
/// absorption feel (fast / medium / slow / drinks / other) and searchable.
enum EmojiLibrary {
    static let sections: [(title: String, items: [FoodEmoji])] = [
        ("Fast", [
            .init(emoji: "🍭", keywords: ["candy", "lollipop", "sugar", "sweet"]),
            .init(emoji: "🍬", keywords: ["candy", "sweet", "sugar"]),
            .init(emoji: "🍯", keywords: ["honey", "syrup", "sweet"]),
            .init(emoji: "🍉", keywords: ["watermelon", "melon", "fruit"]),
            .init(emoji: "🍇", keywords: ["grapes", "fruit"]),
            .init(emoji: "🍓", keywords: ["strawberry", "berry", "fruit"]),
            .init(emoji: "🫐", keywords: ["blueberries", "berry", "fruit"]),
            .init(emoji: "🍒", keywords: ["cherry", "cherries", "fruit"]),
            .init(emoji: "🍌", keywords: ["banana", "fruit"]),
            .init(emoji: "🍊", keywords: ["orange", "tangerine", "citrus", "fruit"]),
            .init(emoji: "🍎", keywords: ["apple", "fruit"]),
            .init(emoji: "🍏", keywords: ["apple", "green apple", "fruit"]),
            .init(emoji: "🍐", keywords: ["pear", "fruit"]),
            .init(emoji: "🍑", keywords: ["peach", "fruit"]),
            .init(emoji: "🥭", keywords: ["mango", "fruit"]),
            .init(emoji: "🍍", keywords: ["pineapple", "fruit"]),
            .init(emoji: "🥝", keywords: ["kiwi", "fruit"]),
            .init(emoji: "🍈", keywords: ["melon", "fruit"]),
            .init(emoji: "🍋", keywords: ["lemon", "citrus", "fruit"]),
            .init(emoji: "🍧", keywords: ["shaved ice", "dessert", "sweet"]),
            .init(emoji: "🍦", keywords: ["ice cream", "soft serve", "dessert"]),
            .init(emoji: "🧁", keywords: ["cupcake", "dessert", "sweet"]),
            .init(emoji: "🍪", keywords: ["cookie", "biscuit", "dessert"]),
            .init(emoji: "🍿", keywords: ["popcorn", "snack"])
        ]),
        ("Medium", [
            .init(emoji: "🌮", keywords: ["taco", "mexican"]),
            .init(emoji: "🌯", keywords: ["burrito", "wrap", "mexican"]),
            .init(emoji: "🫓", keywords: ["flatbread", "pita", "naan", "bread"]),
            .init(emoji: "🥙", keywords: ["pita", "gyro", "kebab", "wrap"]),
            .init(emoji: "🍞", keywords: ["bread", "toast", "loaf"]),
            .init(emoji: "🥖", keywords: ["baguette", "bread"]),
            .init(emoji: "🥨", keywords: ["pretzel", "bread"]),
            .init(emoji: "🥯", keywords: ["bagel", "bread"]),
            .init(emoji: "🥪", keywords: ["sandwich", "sub"]),
            .init(emoji: "🍚", keywords: ["rice", "grain"]),
            .init(emoji: "🍙", keywords: ["rice ball", "onigiri", "rice"]),
            .init(emoji: "🍘", keywords: ["rice cracker", "rice"]),
            .init(emoji: "🍜", keywords: ["ramen", "noodles", "soup"]),
            .init(emoji: "🍝", keywords: ["pasta", "spaghetti", "noodles"]),
            .init(emoji: "🍲", keywords: ["stew", "soup", "hot pot"]),
            .init(emoji: "🥘", keywords: ["paella", "pan", "stew"]),
            .init(emoji: "🥗", keywords: ["salad", "greens", "vegetables"]),
            .init(emoji: "🥔", keywords: ["potato", "vegetable"]),
            .init(emoji: "🌽", keywords: ["corn", "vegetable"]),
            .init(emoji: "🥕", keywords: ["carrot", "vegetable"]),
            .init(emoji: "🥦", keywords: ["broccoli", "vegetable"]),
            .init(emoji: "🍠", keywords: ["sweet potato", "yam", "vegetable"]),
            .init(emoji: "🥟", keywords: ["dumpling", "gyoza", "potsticker"]),
            .init(emoji: "🍣", keywords: ["sushi", "fish", "rice"]),
            .init(emoji: "🍱", keywords: ["bento", "box", "meal"])
        ]),
        ("Slow", [
            .init(emoji: "🍕", keywords: ["pizza", "cheese"]),
            .init(emoji: "🍔", keywords: ["burger", "hamburger", "cheeseburger"]),
            .init(emoji: "🍟", keywords: ["fries", "chips", "fried"]),
            .init(emoji: "🌭", keywords: ["hot dog", "sausage"]),
            .init(emoji: "🥓", keywords: ["bacon", "pork", "fat"]),
            .init(emoji: "🥩", keywords: ["steak", "meat", "beef"]),
            .init(emoji: "🍖", keywords: ["meat", "bone", "rib"]),
            .init(emoji: "🍗", keywords: ["chicken", "poultry", "drumstick"]),
            .init(emoji: "🧀", keywords: ["cheese", "dairy"]),
            .init(emoji: "🥚", keywords: ["egg"]),
            .init(emoji: "🍳", keywords: ["egg", "fried egg", "breakfast"]),
            .init(emoji: "🥜", keywords: ["peanuts", "nuts", "fat"]),
            .init(emoji: "🌰", keywords: ["chestnut", "nut"]),
            .init(emoji: "🥑", keywords: ["avocado", "fat"]),
            .init(emoji: "🧈", keywords: ["butter", "fat", "dairy"]),
            .init(emoji: "🥞", keywords: ["pancakes", "breakfast"]),
            .init(emoji: "🧇", keywords: ["waffle", "breakfast"]),
            .init(emoji: "🍩", keywords: ["donut", "doughnut", "dessert"]),
            .init(emoji: "🎂", keywords: ["cake", "birthday", "dessert"]),
            .init(emoji: "🍰", keywords: ["cake", "shortcake", "dessert"]),
            .init(emoji: "🥧", keywords: ["pie", "dessert"]),
            .init(emoji: "🍫", keywords: ["chocolate", "dessert", "sweet"]),
            .init(emoji: "🍮", keywords: ["custard", "flan", "pudding", "dessert"])
        ]),
        ("Drinks", [
            .init(emoji: "🥤", keywords: ["soda", "drink", "cup", "juice"]),
            .init(emoji: "🧃", keywords: ["juice", "box", "drink"]),
            .init(emoji: "🧋", keywords: ["boba", "bubble tea", "drink"]),
            .init(emoji: "🥛", keywords: ["milk", "dairy", "drink"]),
            .init(emoji: "☕️", keywords: ["coffee", "tea", "drink"]),
            .init(emoji: "🍵", keywords: ["tea", "matcha", "drink"]),
            .init(emoji: "🧉", keywords: ["mate", "drink"]),
            .init(emoji: "🍺", keywords: ["beer", "alcohol", "drink"]),
            .init(emoji: "🍷", keywords: ["wine", "alcohol", "drink"]),
            .init(emoji: "🥂", keywords: ["champagne", "alcohol", "drink"]),
            .init(emoji: "🍹", keywords: ["cocktail", "alcohol", "drink"]),
            .init(emoji: "🍸", keywords: ["martini", "cocktail", "alcohol"])
        ]),
        ("Other", [
            .init(emoji: "🍽️", keywords: ["meal", "plate", "food", "generic"]),
            .init(emoji: "🥣", keywords: ["bowl", "cereal", "soup"]),
            .init(emoji: "🍤", keywords: ["shrimp", "prawn", "seafood", "fried"]),
            .init(emoji: "🦞", keywords: ["lobster", "seafood"]),
            .init(emoji: "🦐", keywords: ["shrimp", "seafood"]),
            .init(emoji: "🐟", keywords: ["fish", "seafood"]),
            .init(emoji: "🍄", keywords: ["mushroom", "vegetable"]),
            .init(emoji: "🫑", keywords: ["pepper", "bell pepper", "vegetable"]),
            .init(emoji: "🍅", keywords: ["tomato", "vegetable"]),
            .init(emoji: "🥒", keywords: ["cucumber", "pickle", "vegetable"]),
            .init(emoji: "🫘", keywords: ["beans", "legume"]),
            .init(emoji: "🧆", keywords: ["falafel", "meatball"]),
            .init(emoji: "🍛", keywords: ["curry", "rice"]),
            .init(emoji: "🍥", keywords: ["fish cake", "narutomaki"]),
            .init(emoji: "🥮", keywords: ["mooncake", "dessert"])
        ])
    ]

    /// All entries flat, for search.
    static let all: [FoodEmoji] = sections.flatMap { $0.items }

    /// Case-insensitive keyword/emoji search.
    static func search(_ query: String) -> [FoodEmoji] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return all }
        return all.filter { item in
            item.emoji == q || item.keywords.contains { $0.contains(q) }
        }
    }
}

/// Reusable camera/library image picker.
struct MealImagePicker: UIViewControllerRepresentable {
    @Binding var image: UIImage?
    let source: UIImagePickerController.SourceType
    let onPicked: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.delegate = context.coordinator
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(source) ? source : .photoLibrary
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: MealImagePicker
        init(_ parent: MealImagePicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let img = info[.originalImage] as? UIImage {
                parent.image = img
                parent.onPicked(true)
            }
            picker.dismiss(animated: true)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true)
        }
    }
}
