//
//  Created by Jakub Domaszewicz on 23/12/2023.
//  Copyright © 2023-2024 Aidlab. All rights reserved.
//

/// The raw value is the code the core reports.
public enum Exercise: Int, Sendable {
    case pushUp = 0
    case jump = 1
    case sitUp = 2
    case burpee = 3
    case pullUp = 4
    case squat = 5
    /// A period: reported when it starts and again when it ends.
    case plank = 6
}
