import SwiftUI

/// The Board as RN's bottom sheet (`MobileBoardSheet.tsx:39-90`): grabber, "Board" with a close button, and a
/// tap on the dimmed thread or a swipe down closes it.
struct ThreadBoardSheet: View {
    let viewModel: ThreadBoardViewModel
    let onClose: () -> Void

    var body: some View {
        #if os(iOS)
        ThreadBoardScreenView(viewModel: viewModel, onClose: onClose)
            .presentationDetents([.custom(ThreadBoardSheetDetent.self)])
            .presentationDragIndicator(.visible)
        #else
        ThreadBoardScreenView(viewModel: viewModel, onClose: onClose)
        #endif
    }
}

#if os(iOS)
/// RN's sheet height (`adaptive-viewport.ts:568-579`): 62% of the safe height on a phone, 85% in a wide window,
/// the whole band when the window is short. `maxDetentValue` is the sheet's safe height.
struct ThreadBoardSheetDetent: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? {
        ThreadBoardSheetDetent.fraction(
            verticalCompact: context.verticalSizeClass == .compact,
            horizontalRegular: context.horizontalSizeClass == .regular
        ) * context.maxDetentValue
    }

    static func fraction(verticalCompact: Bool, horizontalRegular: Bool) -> CGFloat {
        if verticalCompact { return 1 }
        return horizontalRegular ? 0.85 : 0.62
    }
}
#endif
