import Foundation

/// The composition boundary for creation flows. Views never resolve services or
/// construct models; a coordinator requests one model for each presentation.
@MainActor protocol CreationFlowFactory {
    func projectEditor(project: Project?, service: any ProjectService) -> ProjectEditorViewModel
}

extension CreationFlowFactory {
    /// New Project on a paired Mac: its folders are chosen in a browser of our own.
    func remoteProjectEditor(service: RemoteProjectService) -> ProjectEditorViewModel {
        let folders = RemoteFolderPicker(service: service)
        return ProjectEditorViewModel(project: nil, service: service, chooseFolder: { await folders.choose(from: "") },
                                      chooseLocation: { await folders.choose(from: $0) }, remote: folders)
    }
    /// A paired Mac's project's settings: its folder is not changed from here.
    func remoteProjectSettings(project: Project, service: RemoteProjectService) -> ProjectEditorViewModel {
        ProjectEditorViewModel(project: project, service: service, chooseFolder: { nil }, remote: RemoteFolderPicker(service: service))
    }
}

@MainActor struct NativeCreationFlowFactory: CreationFlowFactory {
    var chooseFolder: () async -> String? = NativeFolderPicker.choose
    var chooseFile: (String) async -> String? = NativeFolderPicker.chooseFile(in:)
    var chooseLocation: (String) async -> String? = NativeFolderPicker.chooseLocation(in:)

    func projectEditor(project: Project?, service: any ProjectService) -> ProjectEditorViewModel {
        ProjectEditorViewModel(project: project, service: service, chooseFolder: chooseFolder, chooseFile: chooseFile,
                               chooseLocation: chooseLocation)
    }
}
