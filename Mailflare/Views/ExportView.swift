import SwiftUI
import AppKit

/// The popup of File → Export: which dates to export and where to save the file.
struct ExportView: View {
	let target: ExportTarget

	@Environment(MailStore.self) private var store
	@Environment(\.dismiss) private var dismiss
	@State private var range = ExportRange.all
	@State private var start = Calendar.current.date(byAdding: .month, value: -1, to: .now) ?? .now
	@State private var end = Date.now
	@State private var folder = MailExporter.defaultFolder

	var body: some View {
		ModalScaffold(title: "Export Email", width: 380) {
			VStack(alignment: .leading, spacing: 14) {
				Text("Save the mail of \(target.email) as an mbox file. Junk, Trash and Drafts are left out.")
					.font(Typography.notice).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
				field("Time") {
					Picker("Time", selection: $range) {
						ForEach(ExportRange.allCases) { Text($0.title).tag($0) }
					}
					.labelsHidden()
					.fixedSize()
				}
				if range == .custom {
					field("Start day") {
						DatePicker("Start day", selection: $start, in: ...end, displayedComponents: .date).labelsHidden()
					}
					field("End day") {
						DatePicker("End day", selection: $end, in: start..., displayedComponents: .date).labelsHidden()
					}
				}
				field("Save to") {
					HStack(spacing: 8) {
						Text(folder.lastPathComponent).font(Typography.body).lineLimit(1).truncationMode(.middle).help(folder.path)
						Button("Change…", action: chooseFolder).buttonStyle(.pill)
					}
				}
			}
		} footer: {
			HStack(spacing: 8) {
				Spacer()
				Button("Cancel") { dismiss() }.buttonStyle(.pill).keyboardShortcut(.cancelAction)
				Button("Download") {
					store.export(target, range: range, start: start, end: end, folder: folder)
					dismiss()
				}
				.buttonStyle(.pillProminent)
				.keyboardShortcut(.defaultAction)
			}
		}
	}

	private func field(_ label: String, @ViewBuilder content: () -> some View) -> some View {
		HStack(spacing: 8) {
			Text(label).font(Typography.meta.weight(.medium)).foregroundStyle(.secondary).frame(width: 70, alignment: .leading)
			content()
		}
	}

	private func chooseFolder() {
		let panel = NSOpenPanel()
		panel.canChooseDirectories = true
		panel.canChooseFiles = false
		panel.canCreateDirectories = true
		panel.directoryURL = folder
		panel.prompt = "Choose"
		if panel.runModal() == .OK, let url = panel.url { folder = url }
	}
}

/// The card shown for exports: one row each, with how far it is, and buttons to stop or resume it.
struct ExportBanner: View {
	var jobs: [ExportProgress]
	var resume: (String) -> Void
	var cancel: (String) -> Void

	var body: some View {
		VStack(spacing: 10) {
			ForEach(jobs) { job in
				HStack(spacing: 10) {
					VStack(alignment: .leading, spacing: 4) {
						Text("\(job.error == nil ? "Exporting" : "Stopped:") \(job.email)").font(Typography.bodySemibold).lineLimit(1).truncationMode(.middle)
						// Always a filling bar, never the sliding one, also while the emails are listed.
						ProgressView(value: job.fraction)
						Text(status(job)).font(Typography.meta).monospacedDigit().foregroundStyle(.secondary)
						if let error = job.error {
							Text(error).font(Typography.meta).foregroundStyle(.red).lineLimit(2).help(error)
							Button("Resume") { resume(job.id) }.buttonStyle(.pill)
						}
					}
					TitlebarIconButton(icon: .cancel, help: "Cancel export") { cancel(job.id) }
				}
			}
		}
		.padding(.horizontal, 14)
		.padding(.vertical, 10)
		.frame(width: 300)
		.background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(AppTheme.cardStroke, lineWidth: 1))
		.shadow(color: AppTheme.composerShadow, radius: 12, y: 4)
	}

	private func status(_ job: ExportProgress) -> String {
		if job.retry > 0 { return "Connection problem, retry \(job.retry) of 5…" }
		if job.total == 0 { return job.error == nil ? "Finding emails…" : "Stopped while finding emails" }
		let percent = job.fraction.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down))
		return "\(job.done) of \(job.total) (\(percent))"
	}
}
