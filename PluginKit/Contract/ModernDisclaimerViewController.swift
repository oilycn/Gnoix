import UIKit
import SwiftUI

/// UIKit 快速调用现代免责声明弹窗的桥接控制器
public final class ModernDisclaimerViewController: UIViewController {
    
    private let modalTitle: String
    private let modalSubtitle: String
    private let items: [DisclaimerItem]
    private let onAgree: () -> Void
    private let onDecline: () -> Void
    
    public init(
        title: String,
        subtitle: String,
        items: [DisclaimerItem],
        onAgree: @escaping () -> Void,
        onDecline: @escaping () -> Void
    ) {
        self.modalTitle = title
        self.modalSubtitle = subtitle
        self.items = items
        self.onAgree = onAgree
        self.onDecline = onDecline
        super.init(nibName: nil, bundle: nil)
        
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        
        let modalView = ModernDisclaimerModal(
            title: modalTitle,
            subtitle: modalSubtitle,
            items: items,
            agreeButtonTitle: "同意并继续使用",
            declineButtonTitle: "不同意并退出",
            onAgree: { [weak self] in
                self?.dismiss(animated: true) {
                    self?.onAgree()
                }
            },
            onDecline: { [weak self] in
                self?.dismiss(animated: true) {
                    self?.onDecline()
                }
            }
        )
        
        let hostingController = UIHostingController(rootView: modalView)
        hostingController.view.backgroundColor = .clear
        
        addChild(hostingController)
        view.addSubview(hostingController.view)
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hostingController.view.topAnchor.constraint(equalTo: view.topAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        hostingController.didMove(toParent: self)
    }
}
