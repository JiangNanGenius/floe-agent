// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI

enum BiologyStyle {
    static let spacing:CGFloat=20
    static let contentWidth:CGFloat=1120
    static let fieldRadius:CGFloat=10
    static let canvas=Color(uiColor:.secondarySystemGroupedBackground)
    static let background=Color(uiColor:.systemGroupedBackground)
    static let border=Color.secondary.opacity(0.7)
}
struct BiologySectionHeading:View {
    let title:String
    var detail:String=""
    var body:some View {
        HStack(alignment:.firstTextBaseline) {
            Text(title).font(.headline)
            Spacer(minLength:12)
            if !detail.isEmpty {Text(detail).font(.subheadline).monospacedDigit().foregroundStyle(.secondary)}
        }
    }
}
struct BiologyViewFootnote:View {
    let text:String
    var symbol:String="info.circle"
    var body:some View {Label(text,systemImage:symbol).font(.caption).foregroundStyle(.secondary).frame(maxWidth:.infinity,alignment:.leading).fixedSize(horizontal:false,vertical:true)}
}
struct BiologyControlButtonStyle:ButtonStyle {
    var compact=false
    var expands=false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration:Configuration)->some View {
        configuration.label
            .font(.subheadline.weight(.medium))
            .frame(minWidth:44,maxWidth:expands ? .infinity:nil,minHeight:44)
            .padding(.horizontal,compact ? 0:12)
            .foregroundStyle(configuration.role == .destructive ? Color.red:Color.accentColor)
            .background(configuration.isPressed ? Color.accentColor.opacity(0.14):BiologyStyle.canvas,in:RoundedRectangle(cornerRadius:10))
            .overlay{RoundedRectangle(cornerRadius:10).strokeBorder(BiologyStyle.border,lineWidth:1).allowsHitTesting(false)}
            .contentShape(RoundedRectangle(cornerRadius:10))
            .opacity(enabled ? 1:0.45)
    }
}
struct BiologyPrimaryButtonStyle:ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration:Configuration)->some View {
        configuration.label.font(.subheadline.weight(.semibold)).labelStyle(.titleAndIcon)
            .frame(minWidth:44,maxWidth:.infinity,minHeight:44).padding(.horizontal,12)
            .foregroundStyle(.white)
            .background(Color.accentColor.opacity(configuration.isPressed ? 0.8:1),in:RoundedRectangle(cornerRadius:BiologyStyle.fieldRadius))
            .contentShape(RoundedRectangle(cornerRadius:BiologyStyle.fieldRadius)).opacity(enabled ? 1:0.45)
    }
}
/// Shared 44-point field chrome so native menus and searchable large-option
/// pickers keep identical hit targets, borders and Dynamic Type behavior.
struct BiologyFieldLabel:View {
    let title:String
    let value:String
    var compact=false
    var placeholder:String?=nil
    var body:some View {
        HStack(spacing:8){
            if compact {Text(title).font(.subheadline).foregroundStyle(.primary).lineLimit(1).layoutPriority(1)}
            Text(value.isEmpty ? (placeholder ?? biologyText("Choose","请选择")):value).font(.subheadline).lineLimit(1).truncationMode(.middle).foregroundStyle(.primary).frame(maxWidth:.infinity,alignment:compact ? .trailing:.leading)
            Image(systemName:"chevron.up.chevron.down").font(.caption.weight(.semibold)).foregroundStyle(.tint)
        }.frame(maxWidth:.infinity,minHeight:44).padding(.horizontal,12)
            .background(BiologyStyle.canvas,in:RoundedRectangle(cornerRadius:10))
            .overlay{RoundedRectangle(cornerRadius:10).strokeBorder(BiologyStyle.border,lineWidth:1).allowsHitTesting(false)}
            .contentShape(RoundedRectangle(cornerRadius:10))
    }
}
/// A native selection menu with a full-width 44-point button label. Framing
/// only the Picker's outer view leaves its text-sized hit target ambiguous.
struct BiologyChoiceField<Selection:Hashable,Options:View>:View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let title:String
    @Binding var selection:Selection
    let value:String
    var identifier=""
    var compact=false
    var placeholder:String?=nil
    let options:()->Options
    init(title:String,selection:Binding<Selection>,value:String,identifier:String="",compact:Bool=false,placeholder:String?=nil,@ViewBuilder options:@escaping ()->Options){
        self.title=title;_selection=selection;self.value=value;self.identifier=identifier;self.compact=compact;self.placeholder=placeholder;self.options=options
    }
    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            if !compact || typeSize.isAccessibilitySize {Text(title).font(.subheadline).foregroundStyle(.primary)}
            Menu {
                Picker(title,selection:$selection){options()}
            } label:{
                BiologyFieldLabel(title:title,value:value,compact:compact && !typeSize.isAccessibilitySize,placeholder:placeholder)
            }.buttonStyle(.plain).disabled(value.isEmpty).accessibilityLabel(title).accessibilityValue(value).accessibilityIdentifier(identifier)
        }
    }
}
struct BiologyOption<Selection:Hashable>:Identifiable {
    let value:Selection
    let title:String
    var detail:String=""
    var id:Selection{value}
}
/// Small option sets keep the native menu; large datasets (multi-record FASTA,
/// expression matrices) open a lazy searchable list instead of building an
/// unsearchable menu with thousands of rows.
struct BiologyOptionPicker<Selection:Hashable>:View {
    static var searchableThreshold:Int {12}
    @Environment(\.dynamicTypeSize) private var typeSize
    let title:String
    @Binding var selection:Selection
    let options:[BiologyOption<Selection>]
    var identifier=""
    var compact=false
    var placeholder:String?=nil
    var searchPrompt:String?=nil
    @State private var searching=false
    @State private var query=""
    private var displayValue:String {options.first{$0.value==selection}?.title ?? ""}
    private var filtered:[BiologyOption<Selection>] {
        BiologyNavigation.matchingIndices(titles:options.map(\.title),query:query).map{options[$0]}
    }
    var body:some View {
        if options.count<=Self.searchableThreshold {
            BiologyChoiceField(title:title,selection:$selection,value:displayValue,identifier:identifier,compact:compact,placeholder:placeholder){
                ForEach(options){option in Text(option.title).tag(option.value)}
            }
        } else {
            VStack(alignment:.leading,spacing:8) {
                if !compact || typeSize.isAccessibilitySize {Text(title).font(.subheadline).foregroundStyle(.primary)}
                Button{query="";searching=true}label:{
                    BiologyFieldLabel(title:title,value:displayValue,compact:compact && !typeSize.isAccessibilitySize,placeholder:placeholder)
                }.buttonStyle(.plain).disabled(options.isEmpty)
                    .accessibilityLabel(title).accessibilityValue(displayValue).accessibilityIdentifier(identifier)
                    .sheet(isPresented:$searching){searchSheet}
            }
        }
    }
    private var searchSheet:some View {
        NavigationStack {
            List {
                ForEach(filtered){option in
                    Button {
                        selection=option.value
                        searching=false
                    } label: {
                        HStack(spacing:12) {
                            VStack(alignment:.leading,spacing:3) {
                                Text(option.title).foregroundStyle(.primary).lineLimit(2)
                                if !option.detail.isEmpty {Text(option.detail).font(.caption).foregroundStyle(.secondary)}
                            }
                            Spacer(minLength:8)
                            if option.value==selection {Image(systemName:"checkmark").foregroundStyle(.tint).font(.subheadline.weight(.semibold))}
                        }.frame(minHeight:44).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                if filtered.isEmpty {
                    ContentUnavailableView(biologyText("No matching options","没有匹配的选项"),systemImage:"magnifyingglass",description:Text(query))
                        .listRowBackground(Color.clear)
                }
            }
            .listStyle(.plain)
            .searchable(text:$query,prompt:searchPrompt ?? biologyText("Search options","搜索选项"))
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar{ToolbarItem(placement:.cancellationAction){Button(biologyText("Cancel","取消")){searching=false}}}
        }
        .presentationSizing(.page).presentationCornerRadius(24).presentationDragIndicator(.visible)
    }
}
extension View {
    @ViewBuilder func biologyToolbarLabelStyle(compact:Bool)->some View {
        if compact {self.labelStyle(.iconOnly)}else{self.labelStyle(.titleAndIcon)}
    }
    func biologyCanvas()->some View {background(BiologyStyle.canvas,in:RoundedRectangle(cornerRadius:14)).clipShape(RoundedRectangle(cornerRadius:14))}
    func biologyInputSurface()->some View {
        padding(8).background(BiologyStyle.canvas,in:RoundedRectangle(cornerRadius:10))
            .overlay{RoundedRectangle(cornerRadius:10).strokeBorder(BiologyStyle.border,lineWidth:1).allowsHitTesting(false)}
    }
    func biologyNamedInput(_ title:String)->some View {
        VStack(alignment:.leading,spacing:8){
            Text(title).font(.subheadline).foregroundStyle(.primary)
            self.textFieldStyle(.plain).padding(.horizontal,12).frame(minHeight:44)
                .background(BiologyStyle.canvas,in:RoundedRectangle(cornerRadius:BiologyStyle.fieldRadius))
                .overlay{RoundedRectangle(cornerRadius:BiologyStyle.fieldRadius).strokeBorder(BiologyStyle.border,lineWidth:1).allowsHitTesting(false)}
        }
    }
}
struct BiologyInspectorSection<Content:View>:View {
    let title:String
    let symbol:String
    @ViewBuilder var content:()->Content
    var body:some View {
        VStack(alignment:.leading,spacing:10){
            Label(title,systemImage:symbol).font(.headline).foregroundStyle(.primary)
            content()
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}
struct BiologyPanelHeader:View {
    let title:String
    let detail:String
    let symbol:String
    var body:some View {
        HStack(alignment:.top,spacing:12){
            Image(systemName:symbol).font(.title3).foregroundStyle(.tint).frame(width:32,height:32)
            VStack(alignment:.leading,spacing:4){
                Text(title).font(.headline)
                if !detail.isEmpty{Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)}
            }
            Spacer(minLength:0)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}
#endif
