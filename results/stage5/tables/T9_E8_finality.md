<!-- Reorganisation of depth d after the relayer/settler acted at the depth its configuration permits -->
| object     | config     |   k |   runs | action_depth_blocks   | violating_depths_d       |   in_model_runs(d<=k) |   in_model_violations | consistent_across_modes   |
|:-----------|:-----------|----:|-------:|:----------------------|:-------------------------|----------------------:|----------------------:|:--------------------------|
| redemption | G          |   1 |     18 | [1]                   | [2, 3, 4, 5, 6, 7, 8]    |                     4 |                     0 | True                      |
| redemption | G          |   3 |     18 | [3]                   | [4, 5, 6, 7, 8]          |                     8 |                     0 | True                      |
| redemption | G          |   6 |     18 | [6]                   | [7, 8]                   |                    14 |                     0 | True                      |
| transfer   | G          |   3 |     18 | [3]                   | [4, 5, 6, 7, 8]          |                     8 |                     0 | True                      |
| transfer   | G          |   1 |     18 | [1]                   | [2, 3, 4, 5, 6, 7, 8]    |                     4 |                     0 | True                      |
| transfer   | G          |   6 |     18 | [6]                   | [7, 8]                   |                    14 |                     0 | True                      |
| redemption | B          |   1 |     18 | [0]                   | [1, 2, 3, 4, 5, 6, 7, 8] |                     4 |                     2 | True                      |
| redemption | B          |   3 |     18 | [0]                   | [1, 2, 3, 4, 5, 6, 7, 8] |                     8 |                     6 | True                      |
| redemption | B          |   6 |     18 | [0]                   | [1, 2, 3, 4, 5, 6, 7, 8] |                    14 |                    12 | True                      |
| transfer   | B          |   6 |     18 | [6]                   | [7, 8]                   |                    14 |                     0 | True                      |
| transfer   | B          |   3 |     18 | [3]                   | [4, 5, 6, 7, 8]          |                     8 |                     0 | True                      |
| transfer   | B          |   1 |     18 | [1]                   | [2, 3, 4, 5, 6, 7, 8]    |                     4 |                     0 | True                      |
| transfer   | G-minus-G2 |   1 |     18 | [0]                   | [1, 2, 3, 4, 5, 6, 7, 8] |                     4 |                     2 | True                      |
| transfer   | G-minus-G2 |   6 |     18 | [0]                   | [1, 2, 3, 4, 5, 6, 7, 8] |                    14 |                    12 | True                      |
| redemption | G-minus-G2 |   6 |     18 | [6]                   | [7, 8]                   |                    14 |                     0 | True                      |
| redemption | G-minus-G2 |   3 |     18 | [3]                   | [4, 5, 6, 7, 8]          |                     8 |                     0 | True                      |
| redemption | G-minus-G2 |   1 |     18 | [1]                   | [2, 3, 4, 5, 6, 7, 8]    |                     4 |                     0 | True                      |
| transfer   | G-minus-G2 |   3 |     18 | [0]                   | [1, 2, 3, 4, 5, 6, 7, 8] |                     8 |                     6 | True                      |
| transfer   | G-minus-G4 |   1 |     18 | [1]                   | [2, 3, 4, 5, 6, 7, 8]    |                     4 |                     0 | True                      |
| redemption | G-minus-G4 |   6 |     18 | [0]                   | [1, 2, 3, 4, 5, 6, 7, 8] |                    14 |                    12 | True                      |
| redemption | G-minus-G4 |   3 |     18 | [0]                   | [1, 2, 3, 4, 5, 6, 7, 8] |                     8 |                     6 | True                      |
| redemption | G-minus-G4 |   1 |     18 | [0]                   | [1, 2, 3, 4, 5, 6, 7, 8] |                     4 |                     2 | True                      |
| transfer   | G-minus-G4 |   3 |     18 | [3]                   | [4, 5, 6, 7, 8]          |                     8 |                     0 | True                      |
| transfer   | G-minus-G4 |   6 |     18 | [6]                   | [7, 8]                   |                    14 |                     0 | True                      |
