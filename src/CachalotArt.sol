// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {SSTORE2} from "solady/utils/SSTORE2.sol";
import {Base64} from "solady/utils/Base64.sol";
import {LibString} from "solady/utils/LibString.sol";
import {ICachalotArt, WhaleView} from "./interfaces/ICachalot.sol";

/// @title Cachalot art
/// @notice Holds the 60 whale cards (12 breeds x 5 forms, WebP) on Ink and writes each whale's metadata.
/// The owner uploads the cards, then locks them. After `lock` nothing here can change, and trading
/// cannot open before it.
contract CachalotArt is ICachalotArt, Ownable2Step {
    using LibString for uint256;

    uint256 public constant BREEDS = 12;
    uint256 public constant FORMS = 5;

    bool public locked;
    mapping(uint256 => address[]) private _chunks; // card key => SSTORE2 pointers

    event ChunkAdded(uint8 breed, uint8 form, uint256 index, address pointer, uint256 size);
    event CardCleared(uint8 breed, uint8 form);
    event Locked(bytes32 artHash);

    error IsLocked();
    error BadCard();
    error MissingCard(uint8 breed, uint8 form);

    constructor(address owner_) Ownable(owner_) {}

    // --------------------------------------------------------------- upload

    function addChunk(uint8 breed, uint8 form, bytes calldata data) external onlyOwner {
        if (locked) revert IsLocked();
        uint256 k = _key(breed, form);
        address p = SSTORE2.write(data);
        _chunks[k].push(p);
        emit ChunkAdded(breed, form, _chunks[k].length - 1, p, data.length);
    }

    function clearCard(uint8 breed, uint8 form) external onlyOwner {
        if (locked) revert IsLocked();
        delete _chunks[_key(breed, form)];
        emit CardCleared(breed, form);
    }

    /// @notice Freezes the art forever. Every one of the 60 cards must be present.
    function lock() external onlyOwner {
        if (locked) revert IsLocked();
        for (uint8 b; b < BREEDS; ++b) {
            for (uint8 f = 1; f <= FORMS; ++f) {
                if (_chunks[_key(b, f)].length == 0) revert MissingCard(b, f);
            }
        }
        locked = true;
        emit Locked(artHash());
    }

    // ---------------------------------------------------------------- reads

    function card(uint8 breed, uint8 form) public view returns (bytes memory out) {
        address[] storage ps = _chunks[_key(breed, form)];
        for (uint256 i; i < ps.length; ++i) {
            out = bytes.concat(out, SSTORE2.read(ps[i]));
        }
    }

    function cardHash(uint8 breed, uint8 form) public view returns (bytes32) {
        return keccak256(card(breed, form));
    }

    /// @notice One hash over all 60 card hashes, in breed then form order. Anyone can recompute it from the
    /// published image files.
    function artHash() public view returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](BREEDS * FORMS);
        for (uint8 b; b < BREEDS; ++b) {
            for (uint8 f = 1; f <= FORMS; ++f) {
                // Reuse the same memory for every card, so checking all 60 stays cheap.
                uint256 fmp;
                assembly {
                    fmp := mload(0x40)
                }
                bytes32 h = cardHash(b, f);
                assembly {
                    mstore(0x40, fmp)
                }
                hashes[_key(b, f)] = h;
            }
        }
        return keccak256(abi.encodePacked(hashes));
    }

    function breedName(uint8 breed) public pure returns (string memory) {
        string[12] memory n = [
            "Ink Whale",
            "Ash Whale",
            "Tide Whale",
            "Barnacle Whale",
            "Tattooed Whale",
            "Bone Whale",
            "Rust Whale",
            "Storm Whale",
            "Lava Whale",
            "Robot Whale",
            "Ghost Whale",
            "White Whale"
        ];
        return n[breed];
    }

    function formName(uint8 form) public pure returns (string memory) {
        string[5] memory n = ["Calf", "Hunter", "Alpha", "Challenger", "Cachalot"];
        return n[form - 1];
    }

    function tokenURI(WhaleView calldata w, uint256) external view returns (string memory) {
        string memory id = w.id.toString();
        string memory name;
        string memory image;
        string memory breedAttrs;
        if (w.drawn) {
            name = string.concat(breedName(w.breed), " ", uint256(w.serial).toString(), " of ", uint256(w.breedCount).toString());
            image = string.concat("data:image/webp;base64,", Base64.encode(card(w.breed, w.form)));
            breedAttrs = string.concat(
                '{"trait_type":"Breed","value":"', breedName(w.breed), '"},',
                '{"trait_type":"Serial","value":"', uint256(w.serial).toString(), " of ", uint256(w.breedCount).toString(), '"},'
            );
        } else {
            name = string.concat("Whale #", id, ", breed being drawn");
            image = string.concat("data:image/svg+xml;base64,", Base64.encode(bytes(_drawingSvg(w.form))));
            breedAttrs = '{"trait_type":"Breed","value":"Being drawn"},';
        }

        string memory json = string.concat(
            '{"name":"', name,
            '","description":"Whale #', id,
            ". Its form follows the $CACHALOT balance of the wallet that holds it. Selling this NFT moves that whole balance with it. The picture is stored on Ink.",
            '","image":"', image,
            '","attributes":[', breedAttrs,
            '{"trait_type":"Form","value":"', formName(w.form), '"},',
            '{"trait_type":"Share of supply","value":"', _share(w.balance), '"},',
            '{"trait_type":"Seat","value":"', w.seated ? "Held" : "None", '"},',
            '{"trait_type":"Former Cachalot","value":"', w.formerCachalot ? "Yes" : "No", '"},',
            '{"display_type":"date","trait_type":"Born","value":', uint256(w.bornAt).toString(), "}]}"
        );
        return string.concat("data:application/json;base64,", Base64.encode(bytes(json)));
    }

    function contractURI() external view virtual returns (string memory) {
        string memory json = string.concat(
            '{"name":"Cachalot Whales","description":"One whale per wallet on Ink. Buy $CACHALOT and your whale grows, sell and it shrinks. Only 8 become Cachalot.","image":"data:image/webp;base64,',
            Base64.encode(card(8, 5)),
            '"}'
        );
        return string.concat("data:application/json;base64,", Base64.encode(bytes(json)));
    }

    // ------------------------------------------------------------ internals

    function _key(uint8 breed, uint8 form) private pure returns (uint256) {
        if (breed >= BREEDS || form == 0 || form > FORMS) revert BadCard();
        return uint256(breed) * FORMS + (form - 1);
    }

    /// @dev Share of the starting supply with two decimals, for example "0.62%".
    function _share(uint256 balance) private pure returns (string memory) {
        uint256 hundredths = balance / 1e23; // 0.01% of 1,000,000,000 tokens
        uint256 frac = hundredths % 100;
        return string.concat((hundredths / 100).toString(), ".", frac < 10 ? "0" : "", frac.toString(), "%");
    }

    function _drawingSvg(uint8 form) private pure returns (string memory) {
        return string.concat(
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 640 640"><rect width="640" height="640" fill="#071a2b"/>',
            '<circle cx="320" cy="300" r="120" fill="none" stroke="#5ff2d0" stroke-width="6" stroke-dasharray="18 14"/>',
            '<text x="320" y="480" fill="#efe6cf" font-family="Georgia,serif" font-size="34" text-anchor="middle">',
            formName(form),
            ', breed being drawn</text></svg>'
        );
    }
}
